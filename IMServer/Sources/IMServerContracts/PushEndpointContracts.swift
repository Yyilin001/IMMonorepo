import Foundation
import IMCore

/// 推送提供方标识。
///
/// 取值刻意保持很窄：新增提供方是需要评审的服务端改动，而不是由客户端自由传入的字符串。
public enum PushEndpointProvider: String, Codable, Equatable, Sendable {
    /// Apple 推送通知服务。
    case apns
}

/// 推送端点所属的运行环境。
public enum PushEndpointEnvironment: String, Codable, Equatable, Sendable {
    /// 开发环境（沙盒推送地址）。
    case development
    /// 生产环境。
    case production
}

/// 推送端点注册请求。
///
/// 注册必须以将接收唤醒的那台具体设备身份完成认证。提供方令牌是不透明值，
/// 绝不适合写入日志、指标、事件载荷或用户同步记录。
public struct PushDeviceEndpointRegistration: Equatable, Sendable {
    /// 推送提供方。
    public let provider: PushEndpointProvider
    /// 运行环境。
    public let environment: PushEndpointEnvironment
    /// 提供方令牌，已去除首尾空白。
    public let token: String
    /// 可选的设备级锁屏通知富化拉取密钥（仅以派生摘要持久化，绝不回传或落日志）。
    public let pullSecret: String?

    /// 校验并保存注册请求。
    ///
    /// - Parameters:
    ///   - provider: 推送提供方。
    ///   - environment: 运行环境。
    ///   - token: 提供方令牌，去除首尾空白后需非空、不超过 4096 字节且不含空白与控制字符。
    ///   - pullSecret: 可选的通知富化拉取密钥，提供时需为 32...256 字节无空白可见 ASCII 字符。
    /// - Throws: 令牌或拉取密钥不满足约束时抛出
    ///   ``PushDeviceEndpointError/invalidRegistration``。
    public init(
        provider: PushEndpointProvider,
        environment: PushEndpointEnvironment,
        token: String,
        pullSecret: String? = nil
    ) throws {
        let normalized = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, normalized.utf8.count <= 4_096,
              normalized.unicodeScalars.allSatisfy({
                  !$0.properties.isWhitespace && !CharacterSet.controlCharacters.contains($0)
              })
        else { throw PushDeviceEndpointError.invalidRegistration }
        if let pullSecret {
            guard (32...256).contains(pullSecret.utf8.count),
                  pullSecret.unicodeScalars.allSatisfy({
                      $0.isASCII && $0.value >= 0x21 && $0.value <= 0x7E
                  })
            else { throw PushDeviceEndpointError.invalidRegistration }
        }
        self.provider = provider
        self.environment = environment
        self.token = normalized
        self.pullSecret = pullSecret
    }
}

/// 已注册的推送端点。
///
/// 明文令牌只存在于加密持久化边界与已配置的提供方适配器之间。
/// 代次用于避免延迟到达的提供方拒绝把同一设备更新的端点注册停用。
public struct PushDeviceEndpoint: Equatable, Sendable {
    /// 目标设备。
    public let deviceID: DeviceID
    /// 推送提供方。
    public let provider: PushEndpointProvider
    /// 运行环境。
    public let environment: PushEndpointEnvironment
    /// 提供方令牌明文，仅在内存与配置好的适配器之间传递。
    public let token: String
    /// 本次注册的代次，用于栅栏掉延迟到达的停用操作。
    public let generation: UUID

    /// 保存已注册端点。
    ///
    /// - Parameters:
    ///   - deviceID: 目标设备。
    ///   - provider: 推送提供方。
    ///   - environment: 运行环境。
    ///   - token: 提供方令牌明文。
    ///   - generation: 本次注册代次。
    public init(deviceID: DeviceID, provider: PushEndpointProvider, environment: PushEndpointEnvironment, token: String, generation: UUID) {
        self.deviceID = deviceID
        self.provider = provider
        self.environment = environment
        self.token = token
        self.generation = generation
    }
}

/// 推送端点错误。
public enum PushDeviceEndpointError: Error, Equatable, Sendable {
    /// 注册参数不合法。
    case invalidRegistration
    /// 目标设备当前不可用。
    case deviceUnavailable
    /// 依赖或密钥材料不可用。
    case unavailable
    /// 持久化记录缺失或无法解密。
    case malformedPersistence
    /// 需要携带意图版本才能执行该操作。
    case intentVersionRequired
    /// 意图版本已过期。
    case staleIntent
    /// 意图与当前状态冲突。
    case intentConflict
}

/// 推送端点的持久化能力。
public protocol PushDeviceEndpointStore: Sendable {
    /// 注册或更新设备的推送端点。
    ///
    /// - Parameters:
    ///   - actorUserID: 发起注册的用户。
    ///   - deviceID: 目标设备。
    ///   - endpoint: 端点注册内容。
    ///   - now: 服务端统一授时时刻。
    /// - Throws: 设备不可用、意图冲突或持久化失败时抛出。
    func register(
        actorUserID: UserID,
        deviceID: DeviceID,
        endpoint: PushDeviceEndpointRegistration,
        now: Date
    ) async throws
    func endpoint(for deviceID: DeviceID) async throws -> PushDeviceEndpoint?
    func disable(_ endpoint: PushDeviceEndpoint, now: Date) async throws
    func disableOwnedEndpoint(
        actorUserID: UserID,
        deviceID: DeviceID,
        now: Date
    ) async throws
}

public enum PushEndpointIntent: Sendable {
    case enabled(PushDeviceEndpointRegistration)
    case disabled
}

/// 版本化 HTTP 契约所需的条件写能力。
///
/// 任期与修订本身不包含提供方令牌，也不授予任何认证权限。
public protocol PushEndpointIntentStoring: Sendable {
    func intentEpoch(actorUserID: UserID, deviceID: DeviceID) async throws -> UInt64
    func claimIntentSession(actorUserID: UserID, deviceID: DeviceID, claim: PushIntentSessionClaim, now: Date) async throws -> UInt64
    func publishIntent(actorUserID: UserID, deviceID: DeviceID, version: PushIntentVersion, intent: PushEndpointIntent, now: Date) async throws
}
