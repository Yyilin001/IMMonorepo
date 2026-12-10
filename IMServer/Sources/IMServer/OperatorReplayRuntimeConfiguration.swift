import IMServerInfrastructure
import IMServerApplication
import IMServerContracts
import Foundation

/// 运维重放服务的监听配置。
///
/// 该服务只允许回环可达；部署方若要对外提供，只能通过单独审批的运维通道
/// （例如堡垒机或 mTLS 代理），绝不与公网 TLS 网关共用端口。
public struct OperatorReplayListenerConfiguration: Equatable, Sendable {
    /// 监听主机，仅允许回环地址。
    public let host: String
    /// 监听端口。
    public let port: Int

    /// 校验并保存监听配置。
    ///
    /// - Parameters:
    ///   - host: 监听主机，仅接受 `127.0.0.1` 或 `::1`。
    ///   - port: 监听端口，需落在 `1...65535`。
    /// - Throws: 主机或端口不满足约束时抛出
    ///   ``GatewayRuntimeConfigurationError/invalid(_:)``。
    public init(host: String, port: Int) throws {
        guard host == "127.0.0.1" || host == "::1", (1...65_535).contains(port) else {
            throw GatewayRuntimeConfigurationError.invalid("IM_OPERATOR_REPLAY_LISTEN_HOST/IM_OPERATOR_REPLAY_LISTEN_PORT")
        }
        self.host = host
        self.port = port
    }
}

/// 运维重放进程的运行时配置。
///
/// 所有字段都来自环境变量，且校验集中在初始化阶段完成：
/// 数据库地址与策略、回环监听配置、重放与停用账号两套独立的 Bearer 凭据与运维主体、
/// 用户分片与房间分片存储列表以及能力档位。
public struct OperatorReplayRuntimeConfiguration: Sendable {
    /// 控制库连接地址。
    public let databaseURL: String
    /// PostgreSQL 会话与连接策略。
    public let databasePolicy: PostgresRuntimePolicy
    /// 重放服务的回环监听配置。
    public let listener: OperatorReplayListenerConfiguration
    /// 重放请求的 Bearer 认证器。
    public let authenticator: OperatorReplayBearerAuthenticator
    /// 重放请求的运维主体标识。
    public let operatorPrincipal: String
    /// 账号停用请求的 Bearer 认证器。
    public let accountDisableAuthenticator: OperatorReplayBearerAuthenticator
    /// 账号停用请求的运维主体标识。
    public let accountDisableOperatorPrincipal: String
    /// 用户分片存储配置。
    public let fixedStorage: FixedShardSources
    /// 能力档位标识。
    public let capabilityProfile: String

    /// 从运行环境解析并校验全部配置。
    ///
    /// 房间和用户存储清单均为必需项。进程仅连接主库。
    ///
    /// - Parameter environment: 读取环境变量的运行时视图。
    /// - Throws: 任一必需变量缺失时抛出
    ///   ``GatewayRuntimeConfigurationError/missing(_:)``；取值非法（监听主机、端口、
    ///   Bearer 密钥、运维主体、分片注册表 JSON 或数据库策略）时抛出
    ///   ``GatewayRuntimeConfigurationError/invalid(_:)``。
    public init(environment: any RuntimeEnvironment) throws {
        databaseURL = try requiredEnvironmentValue("IM_DATABASE_URL", environment: environment)
        databasePolicy = try .init(environment: environment)
        listener = try .init(
            host: requiredEnvironmentValue("IM_OPERATOR_REPLAY_LISTEN_HOST", environment: environment),
            port: requiredEnvironmentInteger("IM_OPERATOR_REPLAY_LISTEN_PORT", environment: environment)
        )
        let token = try requiredEnvironmentValue("IM_OPERATOR_REPLAY_BEARER_TOKEN_BASE64", environment: environment)
        do {
            authenticator = try .init(base64EncodedBearerToken: token)
        } catch {
            throw GatewayRuntimeConfigurationError.invalid("IM_OPERATOR_REPLAY_BEARER_TOKEN_BASE64")
        }
        let principal = try requiredEnvironmentValue("IM_OPERATOR_REPLAY_PRINCIPAL", environment: environment)
        guard DurableWorkOperatorReplayService.isValidPrincipal(principal) else {
            throw GatewayRuntimeConfigurationError.invalid("IM_OPERATOR_REPLAY_PRINCIPAL")
        }
        operatorPrincipal = principal
        let accountDisableToken = try requiredEnvironmentValue("IM_OPERATOR_ACCOUNT_DISABLE_BEARER_TOKEN_BASE64", environment: environment)
        do {
            accountDisableAuthenticator = try .init(base64EncodedBearerToken: accountDisableToken)
        } catch {
            throw GatewayRuntimeConfigurationError.invalid("IM_OPERATOR_ACCOUNT_DISABLE_BEARER_TOKEN_BASE64")
        }
        let accountDisablePrincipal = try requiredEnvironmentValue("IM_OPERATOR_ACCOUNT_DISABLE_PRINCIPAL", environment: environment)
        guard DurableWorkOperatorReplayService.isValidPrincipal(accountDisablePrincipal) else {
            throw GatewayRuntimeConfigurationError.invalid("IM_OPERATOR_ACCOUNT_DISABLE_PRINCIPAL")
        }
        accountDisableOperatorPrincipal = accountDisablePrincipal
        capabilityProfile = try requiredEnvironmentValue("IM_CAPABILITY_PROFILE", environment: environment)
        let explicitUserBuckets = try configuredUserShardBuckets(environment: environment)
        fixedStorage = try .init(
            primaryURL: databaseURL,
            roomJSON: environment.value(for: "IM_ROOM_SHARD_STORES_JSON"),
            userJSON: environment.value(for: "IM_USER_SHARD_STORES_JSON"),
            defaultBuckets: explicitUserBuckets
        )
        try databasePolicy.validateConnectionBudget()
    }

}
