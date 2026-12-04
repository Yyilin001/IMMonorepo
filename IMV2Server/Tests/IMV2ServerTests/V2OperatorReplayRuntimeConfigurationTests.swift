@testable import IMV2ServerApplication
@testable import IMV2ServerContracts
import Foundation
@testable import IMV2Server
@testable import IMV2ServerInfrastructure
import Testing

struct V2OperatorReplayRuntimeConfigurationTests {
    @Test("operator replay configuration requires loopback listener, explicit credential and audited principal")
    func parsesStrictConfiguration() throws {
        let configuration = try V2OperatorReplayRuntimeConfiguration(environment: V2DictionaryRuntimeEnvironment(values))
        let expectedListener = try V2OperatorReplayListenerConfiguration(host: "127.0.0.1", port: 9445)
        #expect(configuration.listener == expectedListener)
        #expect(configuration.authenticator.isAuthorized(bearerToken: values["IM_V2_OPERATOR_REPLAY_BEARER_TOKEN_BASE64"]))
        #expect(!configuration.authenticator.isAuthorized(bearerToken: "wrong"))
        #expect(configuration.operatorPrincipal == "oncall-primary")
        #expect(configuration.accountDisableAuthenticator.isAuthorized(bearerToken: values["IM_V2_OPERATOR_ACCOUNT_DISABLE_BEARER_TOKEN_BASE64"]))
        #expect(!configuration.accountDisableAuthenticator.isAuthorized(bearerToken: values["IM_V2_OPERATOR_REPLAY_BEARER_TOKEN_BASE64"]))
        #expect(configuration.accountDisableOperatorPrincipal == "account-safety-primary")
        #expect(configuration.capabilityProfile == "base")
        #expect(configuration.fixedStorage.room.shardID == "room-a")
        #expect(configuration.fixedStorage.user.bucket == "users-primary")
    }

    @Test("operator replay configuration rejects public listener and weak credential")
    func rejectsUnsafeConfiguration() {
        var publicValues = values
        publicValues["IM_V2_OPERATOR_REPLAY_LISTEN_HOST"] = "0.0.0.0"
        #expect(throws: V2GatewayRuntimeConfigurationError.invalid("IM_V2_OPERATOR_REPLAY_LISTEN_HOST/IM_V2_OPERATOR_REPLAY_LISTEN_PORT")) {
            _ = try V2OperatorReplayRuntimeConfiguration(environment: V2DictionaryRuntimeEnvironment(publicValues))
        }
        var weakValues = values
        weakValues["IM_V2_OPERATOR_REPLAY_BEARER_TOKEN_BASE64"] = Data(repeating: 1, count: 31).base64EncodedString()
        #expect(throws: V2GatewayRuntimeConfigurationError.invalid("IM_V2_OPERATOR_REPLAY_BEARER_TOKEN_BASE64")) {
            _ = try V2OperatorReplayRuntimeConfiguration(environment: V2DictionaryRuntimeEnvironment(weakValues))
        }
        var weakAccountDisableValues = values
        weakAccountDisableValues["IM_V2_OPERATOR_ACCOUNT_DISABLE_BEARER_TOKEN_BASE64"] = Data(repeating: 1, count: 31).base64EncodedString()
        #expect(throws: V2GatewayRuntimeConfigurationError.invalid("IM_V2_OPERATOR_ACCOUNT_DISABLE_BEARER_TOKEN_BASE64")) {
            _ = try V2OperatorReplayRuntimeConfiguration(environment: V2DictionaryRuntimeEnvironment(weakAccountDisableValues))
        }
    }

    @Test("operator requires exactly one room source on its primary database", arguments: [
        "[]", #"[{"shard_id":"room-a","database_url":"postgres://other/db"}]"#,
        #"[{"shard_id":"room-a","database_url":"postgres://v2:password@db/im_v2"},{"shard_id":"room-b","database_url":"postgres://v2:password@db/im_v2"}]"#
    ])
    func rejectsInvalidOwners(raw: String) {
        var configured = values
        configured["IM_V2_ROOM_SHARD_STORES_JSON"] = raw
        #expect(throws: V2GatewayRuntimeConfigurationError.invalid("IM_V2_ROOM_SHARD_STORES_JSON")) {
            try V2OperatorReplayRuntimeConfiguration(environment: V2DictionaryRuntimeEnvironment(configured))
        }
    }

    @Test("one operator pool fits exactly two loops of four connections")
    func workloadBudget() throws {
        var configured = values
        configured["IM_V2_DATABASE_MAX_TOTAL_CONNECTIONS"] = "7"
        #expect(throws: V2GatewayRuntimeConfigurationError.invalid("IM_V2_DATABASE_MAX_TOTAL_CONNECTIONS")) {
            try V2OperatorReplayRuntimeConfiguration(environment: V2DictionaryRuntimeEnvironment(configured))
        }
        configured["IM_V2_DATABASE_MAX_TOTAL_CONNECTIONS"] = "8"
        _ = try V2OperatorReplayRuntimeConfiguration(environment: V2DictionaryRuntimeEnvironment(configured))
    }

    private var values: [String: String] {
        [
            "IM_V2_DATABASE_URL": "postgres://v2:password@db/im_v2",
            "IM_V2_DATABASE_EVENT_LOOP_THREADS": "2",
            "IM_V2_DATABASE_MAX_CONNECTIONS_PER_EVENT_LOOP": "4",
            "IM_V2_DATABASE_MAX_TOTAL_CONNECTIONS": "32",
            "IM_V2_DATABASE_CONNECT_TIMEOUT_MS": "5000",
            "IM_V2_DATABASE_POOL_TIMEOUT_MS": "3000",
            "IM_V2_DATABASE_STATEMENT_TIMEOUT_MS": "30000",
            "IM_V2_DATABASE_LOCK_TIMEOUT_MS": "5000",
            "IM_V2_DATABASE_IDLE_TRANSACTION_TIMEOUT_MS": "60000",
            "IM_V2_OPERATOR_REPLAY_LISTEN_HOST": "127.0.0.1",
            "IM_V2_OPERATOR_REPLAY_LISTEN_PORT": "9445",
            "IM_V2_OPERATOR_REPLAY_BEARER_TOKEN_BASE64": Data(repeating: 12, count: 32).base64EncodedString(),
            "IM_V2_OPERATOR_REPLAY_PRINCIPAL": "oncall-primary",
            "IM_V2_OPERATOR_ACCOUNT_DISABLE_BEARER_TOKEN_BASE64": Data(repeating: 13, count: 32).base64EncodedString(),
            "IM_V2_OPERATOR_ACCOUNT_DISABLE_PRINCIPAL": "account-safety-primary",
            "IM_V2_CAPABILITY_PROFILE": "base",
            "IM_V2_ROOM_SHARD_STORES_JSON": #"[{"shard_id":"room-a","database_url":"postgres://v2:password@db/im_v2"}]"#,
            "IM_V2_USER_SHARD_STORES_JSON": #"[{"bucket":"users-primary","database_url":"postgres://v2:password@db/im_v2","schema":"im_v2"}]"#
        ]
    }
}
