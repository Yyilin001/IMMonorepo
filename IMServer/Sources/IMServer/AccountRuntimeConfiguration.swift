import IMServerInfrastructure
import IMServerApplication
import IMServerContracts
import Foundation

/// 账号服务的监听配置。
public struct AccountListenerConfiguration: Equatable, Sendable {
    /// 监听主机，仅允许回环地址。
    public let host: String
    /// 监听端口。
    public let port: Int

    /// 校验并保存监听配置。
    ///
    /// 账号进程刻意只作为内网 HTTP 监听者，TLS 终结边缘必须是唯一的公网调用方：
    /// 直接绑定公网接口会在缺少已批准的 TLS 与限流策略时暴露密码与通行密钥接口。
    ///
    /// - Parameters:
    ///   - host: 监听主机，仅接受 `127.0.0.1` 或 `::1`。
    ///   - port: 监听端口，需落在 `1...65535`。
    /// - Throws: 主机或端口不满足约束时抛出
    ///   ``GatewayRuntimeConfigurationError/invalid(_:)``。
    public init(host: String, port: Int) throws {
        guard host == "127.0.0.1" || host == "::1", (1 ... 65_535).contains(port) else {
            throw GatewayRuntimeConfigurationError.invalid("IM_ACCOUNT_LISTEN_HOST/IM_ACCOUNT_LISTEN_PORT")
        }
        self.host = host
        self.port = port
    }
}

/// 隔离的账号与设备凭据服务运行时配置。
///
/// 它与 TLS 网关刻意分离，使凭据重放密钥与断言签名密钥永远不进入网关进程。
public struct AccountRuntimeConfiguration: Sendable {
    /// 控制库连接地址。
    public let databaseURL: String
    /// PostgreSQL 会话与连接策略。
    public let databasePolicy: PostgresRuntimePolicy
    /// 账号服务监听配置。
    public let listener: AccountListenerConfiguration
    /// 访问令牌 HMAC 密钥。
    public let accessTokenKey: AccessTokenHMACKey
    /// 密钥轮换过渡期保留的旧验证密钥列表，仅用于验签历史会话票据。
    public let accessTokenVerificationKeys: [AccessTokenHMACKey]
    /// 凭据重放信封密钥。
    public let replayEnvelopeKey: CredentialReplayEnvelopeKey
    /// 推送端点信封密钥。
    public let pushEndpointEnvelopeKey: PushEndpointEnvelopeKey
    /// 边缘授权共享密钥。
    public let edgeAuthorizationSecret: AccountEdgeAuthorizationSecret
    /// 边缘客户端限流假名化密钥。
    public let edgeClientRateLimitKey: AccountEdgeClientRateLimitKey
    /// 账号断言 HMAC 密钥材料。
    public let accountAssertionKey: Data
    /// 群邀请令牌 HMAC 密钥材料。
    public let groupInviteTokenHMACKey: Data
    /// 本进程使用的容量档位。
    public let capacityProfile: CapacityProfile
    /// 密码登录失败限流策略。
    public let passwordLoginRateLimit: PasswordLoginRateLimitPolicy
    /// 边缘客户端限流预算。
    public let edgeClientRateLimit: AccountEdgeClientRateLimitPolicy
    /// 公开身份查询限流预算。
    public let publicIdentityLookupRateLimit: PublicIdentityLookupRateLimitPolicy
    /// 设备注册策略。
    public let deviceRegistrationPolicy: DeviceRegistrationPolicy
    public let fixedStorage: FixedShardSources

    /// 从运行环境解析并校验全部配置。
    ///
    /// - Parameter environment: 读取环境变量的运行时视图。
    /// - Throws: 必需变量缺失时抛出
    ///   ``GatewayRuntimeConfigurationError/missing(_:)``；
    ///   密钥材料、监听配置、数据库策略、容量档位或任一限流策略非法时抛出
    ///   ``GatewayRuntimeConfigurationError/invalid(_:)``。
    public init(environment: any RuntimeEnvironment) throws {
        databaseURL = try requiredEnvironmentValue("IM_DATABASE_URL", environment: environment)
        databasePolicy = try .init(environment: environment)
        // Pair-route fencing holds a connection across an owner callback.
        // Reserve one route connection without consuming nested coordination capacity.
        guard databasePolicy.maximumConnectionsPerEventLoop >= 2 else {
            throw GatewayRuntimeConfigurationError.invalid("IM_DATABASE_MAX_CONNECTIONS_PER_EVENT_LOOP")
        }
        let roomSelectors = try configuredRoomShardIDs(environment: environment)
        let explicitUserBuckets = try configuredUserShardBuckets(environment: environment)
        fixedStorage = try .init(
            primaryURL: databaseURL,
            roomJSON: requiredEnvironmentValue("IM_ROOM_SHARD_STORES_JSON", environment: environment),
            userJSON: requiredEnvironmentValue("IM_USER_SHARD_STORES_JSON", environment: environment),
            directRoomShardIDs: roomSelectors.direct,
            groupRoomShardIDs: roomSelectors.group,
            defaultBuckets: explicitUserBuckets
        )
        // The coordination and pair-route pools together have the same capacity as the primary pool.
        try databasePolicy.validateConnectionBudget(additionalConnections:
            databasePolicy.eventLoopThreads * databasePolicy.maximumConnectionsPerEventLoop)
        listener = try .init(
            host: requiredEnvironmentValue("IM_ACCOUNT_LISTEN_HOST", environment: environment),
            port: requiredEnvironmentInteger("IM_ACCOUNT_LISTEN_PORT", environment: environment)
        )
        accessTokenKey = try .init(base64Encoded: requiredEnvironmentValue("IM_ACCESS_TOKEN_HMAC_KEY_BASE64", environment: environment))
        do {
            accessTokenVerificationKeys = try AccessTokenHMACKey.parseVerificationKeys(
                commaSeparatedBase64: environment.value(for: "IM_ACCESS_TOKEN_HMAC_VERIFICATION_KEYS_BASE64")
            )
        } catch GatewayAuthenticationError.invalidKeyMaterial {
            throw GatewayRuntimeConfigurationError.invalid("IM_ACCESS_TOKEN_HMAC_VERIFICATION_KEYS_BASE64")
        }
        replayEnvelopeKey = try .init(base64Encoded: requiredEnvironmentValue("IM_CREDENTIAL_REPLAY_ENVELOPE_KEY_BASE64", environment: environment))
        pushEndpointEnvelopeKey = try .init(base64Encoded: requiredEnvironmentValue("IM_PUSH_ENDPOINT_ENVELOPE_KEY_BASE64", environment: environment))
        edgeAuthorizationSecret = try .init(base64Encoded: requiredEnvironmentValue("IM_ACCOUNT_EDGE_AUTHORIZATION_SECRET_BASE64", environment: environment))
        do {
            edgeClientRateLimitKey = try .init(base64Encoded: requiredEnvironmentValue("IM_ACCOUNT_CLIENT_RATE_LIMIT_HMAC_KEY_BASE64", environment: environment))
        } catch AccountEdgeClientRateLimitError.invalidKeyMaterial {
            throw GatewayRuntimeConfigurationError.invalid("IM_ACCOUNT_CLIENT_RATE_LIMIT_HMAC_KEY_BASE64")
        }
        let rawAccountAssertionKey = try requiredEnvironmentValue("IM_ACCOUNT_ASSERTION_HMAC_KEY_BASE64", environment: environment)
        guard let accountAssertionKey = Data(base64Encoded: rawAccountAssertionKey), accountAssertionKey.count >= 32 else {
            throw GatewayRuntimeConfigurationError.invalid("IM_ACCOUNT_ASSERTION_HMAC_KEY_BASE64")
        }
        self.accountAssertionKey = accountAssertionKey
        let rawGroupInviteKey = try requiredEnvironmentValue("IM_GROUP_INVITE_TOKEN_HMAC_KEY_BASE64", environment: environment)
        guard let groupInviteTokenHMACKey = Data(base64Encoded: rawGroupInviteKey), groupInviteTokenHMACKey.count >= 32 else {
            throw GatewayRuntimeConfigurationError.invalid("IM_GROUP_INVITE_TOKEN_HMAC_KEY_BASE64")
        }
        self.groupInviteTokenHMACKey = groupInviteTokenHMACKey
        capacityProfile = try .init(
            id: requiredEnvironmentValue("IM_CAPACITY_PROFILE_ID", environment: environment),
            limits: .init(
                maxEligibleMembers: requiredEnvironmentInteger("IM_MAX_ELIGIBLE_MEMBERS", environment: environment),
                maxCommandsPerWindow: requiredEnvironmentInteger("IM_MAX_COMMANDS_PER_WINDOW", environment: environment),

                retryAfterSeconds: requiredEnvironmentInteger("IM_RATE_LIMIT_RETRY_AFTER_SECONDS", environment: environment)
            )
        )
        let maximumFailures = try requiredEnvironmentInteger("IM_PASSWORD_LOGIN_MAX_FAILURES", environment: environment)
        let windowSeconds = try requiredEnvironmentInteger("IM_PASSWORD_LOGIN_WINDOW_SECONDS", environment: environment)
        let lockoutSeconds = try requiredEnvironmentInteger("IM_PASSWORD_LOGIN_LOCKOUT_SECONDS", environment: environment)
        do {
            passwordLoginRateLimit = try .init(
                maximumFailures: maximumFailures,
                window: TimeInterval(windowSeconds),
                lockout: TimeInterval(lockoutSeconds)
            )
        } catch PasswordLoginRateLimitError.invalidPolicy {
            throw GatewayRuntimeConfigurationError.invalid("IM_PASSWORD_LOGIN_MAX_FAILURES/IM_PASSWORD_LOGIN_WINDOW_SECONDS/IM_PASSWORD_LOGIN_LOCKOUT_SECONDS")
        }
        let edgeClientMaximumRequests = try requiredEnvironmentInteger("IM_ACCOUNT_CLIENT_RATE_LIMIT_MAX_REQUESTS", environment: environment)
        let edgeClientWindowSeconds = try requiredEnvironmentInteger("IM_ACCOUNT_CLIENT_RATE_LIMIT_WINDOW_SECONDS", environment: environment)
        do {
            edgeClientRateLimit = try .init(maximumRequests: edgeClientMaximumRequests, window: TimeInterval(edgeClientWindowSeconds))
        } catch AccountEdgeClientRateLimitError.invalidPolicy {
            throw GatewayRuntimeConfigurationError.invalid("IM_ACCOUNT_CLIENT_RATE_LIMIT_MAX_REQUESTS/IM_ACCOUNT_CLIENT_RATE_LIMIT_WINDOW_SECONDS")
        }
        let publicIdentityMaximumQueries = try requiredEnvironmentInteger("IM_PUBLIC_IDENTITY_LOOKUP_MAX_QUERIES", environment: environment)
        let publicIdentityWindowSeconds = try requiredEnvironmentInteger("IM_PUBLIC_IDENTITY_LOOKUP_WINDOW_SECONDS", environment: environment)
        do {
            publicIdentityLookupRateLimit = try .init(maximumQueries: publicIdentityMaximumQueries, window: TimeInterval(publicIdentityWindowSeconds))
        } catch PublicIdentityLookupRateLimitError.invalidPolicy {
            throw GatewayRuntimeConfigurationError.invalid("IM_PUBLIC_IDENTITY_LOOKUP_MAX_QUERIES/IM_PUBLIC_IDENTITY_LOOKUP_WINDOW_SECONDS")
        }
        do {
            deviceRegistrationPolicy = try .init(
                maximumActiveDevices: requiredEnvironmentInteger("IM_MAX_ACTIVE_DEVICES_PER_ACCOUNT", environment: environment),
                maximumNewDevicesPerWindow: requiredEnvironmentInteger("IM_MAX_NEW_DEVICES_PER_WINDOW", environment: environment),
                window: TimeInterval(requiredEnvironmentInteger("IM_DEVICE_REGISTRATION_WINDOW_SECONDS", environment: environment))
            )
        } catch DeviceCredentialServiceError.invalidConfiguration {
            throw GatewayRuntimeConfigurationError.invalid("IM_MAX_ACTIVE_DEVICES_PER_ACCOUNT/IM_MAX_NEW_DEVICES_PER_WINDOW/IM_DEVICE_REGISTRATION_WINDOW_SECONDS")
        }
    }

}
