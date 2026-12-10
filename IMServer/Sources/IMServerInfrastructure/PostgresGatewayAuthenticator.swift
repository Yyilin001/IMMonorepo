import IMServerContracts
import FluentKit
import Foundation
import IMCore
import SQLKit
import Synchronization

/// 通过 PostgreSQL 同一次联表查询认证令牌、设备和撤销状态。
///
/// 用户身份由查询结果确定；有效期取令牌与设备会话期限的较早值。查询完成后再次检查期限，
/// 排除查询等待期间已到期的结果。设备活跃时间属于尽力更新的展示元数据，不参与认证决定。
public struct PostgresGatewayAuthenticator: GatewayAuthenticator {
    /// 令牌和设备状态的数据库依赖。
    private let database: any Database
    private let schema: String
    /// 查询令牌摘要所需的密钥。
    private let tokenKey: AccessTokenHMACKey
    /// 用于查询与完成后期限检查的时间来源。
    private let now: @Sendable () -> Date
    /// 展示元数据写入的本地节流器。
    private let activityWriteGate: DeviceActivityWriteGate

    /// 配置数据库认证与设备活跃时间的尽力更新。
    ///
    /// - Parameters:
    ///   - database: 支持 SQL 的数据库实现；当前实现把非 SQL 配置报告为未认证。
    ///   - tokenKey: 必须与令牌签发时一致的 HMAC 密钥。
    ///   - now: 查询前后读取的可注入服务器时钟。
    ///   - activityWriteGate: 进程内活跃时间写入节流器，默认新建实例。
    public init(
        database: any Database,
        tokenKey: AccessTokenHMACKey,
        now: @escaping @Sendable () -> Date = Date.init,
        activityWriteGate: DeviceActivityWriteGate = .init()
    ) {
        self.database = (database as? EventLoopBalancedDatabase)?.usingObservationSource(.authentication) ?? database
        self.schema = "im"
        self.tokenKey = tokenKey
        self.now = now
        self.activityWriteGate = activityWriteGate
    }

    public init(database: any Database, tokenKey: AccessTokenHMACKey, schema: String) throws {
        guard schema.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil else {
            throw GatewayAuthenticationError.corruptPersistenceState
        }
        self.database = (database as? EventLoopBalancedDatabase)?.usingObservationSource(.authentication) ?? database
        self.tokenKey = tokenKey
        self.schema = schema
        self.now = Date.init
        self.activityWriteGate = .init()
    }

    /// 按令牌摘要和设备标识查询有效、未撤销的普通账户会话。
    ///
    /// - Parameters:
    ///   - accessToken: 非空访问令牌。
    ///   - deviceID: 必须可转换为 UUID 的设备身份。
    /// - Returns: 同一查询所得用户和最早有效期。
    /// - Throws: 无匹配会话、空令牌、无效设备格式或非 SQL 数据库配置时抛出未认证错误；
    ///   不可表示时间或用户数据抛出状态错误；查询失败保留底层错误。
    ///
    /// 查询排除有效的特殊账户。成功查询后可能更新设备活跃时间，该更新失败被忽略。
    /// 返回结果是查询观察时的状态，不构成未来不被撤销的承诺；连接生命周期仍需响应后续撤销事件。
    public func authenticateSession(accessToken: String, deviceID: DeviceID) async throws -> GatewayAuthentication {
        guard !accessToken.isEmpty, let database = database as? any SQLDatabase else {
            throw GatewayAuthenticationError.unauthenticated
        }
        guard let deviceUUID = UUID(uuidString: deviceID.rawValue) else {
            throw GatewayAuthenticationError.unauthenticated
        }
        let observedAt = now()
        guard postgresTimestampCanEncode(observedAt) else {
            throw GatewayAuthenticationError.corruptPersistenceState
        }
        guard let row = try await database.raw("""
            /* im_gateway_authenticate_session */
            SELECT token.user_id, LEAST(token.expires_at, device.session_expires_at) AS expires_at,
                   coalesce(control.latest_change_version,0) AS credential_control_version,
                   device.last_active_at
            FROM \(unsafeRaw: schema).device_access_tokens AS token
            JOIN \(unsafeRaw: schema).auth_devices AS device
              ON device.user_id = token.user_id AND device.device_id = token.device_id
            LEFT JOIN \(unsafeRaw: schema).realtime_device_control_versions AS control
              ON control.user_id = device.user_id AND control.device_id = device.device_id
            WHERE token.token_hmac = \(bind: tokenKey.digest(accessToken))
              AND token.device_id = \(bind: deviceUUID)
              AND token.expires_at > \(bind: observedAt)
              AND token.revoked_at IS NULL
              AND device.revoked_at IS NULL
              AND device.session_expires_at > \(bind: observedAt)
              AND NOT EXISTS (
                  SELECT 1
                  FROM \(unsafeRaw: schema).special_accounts AS special
                  WHERE special.account_user_id = token.user_id
                    AND special.status = 'active'
              )
            """).first(decoding: AuthenticatedSessionRow.self)
        else { throw GatewayAuthenticationError.unauthenticated }
        let completedAt = now()
        guard postgresTimestampCanEncode(completedAt),
              postgresTimestampCanEncode(row.expiresAt) else {
            throw GatewayAuthenticationError.corruptPersistenceState
        }
        guard row.credentialControlVersion >= 0 else { throw GatewayAuthenticationError.corruptPersistenceState }
        guard row.expiresAt > completedAt else { throw GatewayAuthenticationError.unauthenticated }
        guard let userID = try? UserID(row.userID.uuidString) else {
            throw GatewayAuthenticationError.corruptPersistenceState
        }
        // 此时间戳是展示元数据，不是认证状态。本地门控可省去重复的
        // 无效果 UPDATE 往返；PostgreSQL 条件仍是跨副本正确性边界。
        if let activityCutoff = postgresPastTimestamp(now: observedAt, interval: 60),
           row.lastActiveAt.map({ $0 < activityCutoff }) ?? true,
           activityWriteGate.shouldWrite(deviceID: deviceID, at: observedAt) {
            try? await database.raw("""
                /* im_gateway_touch_activity */
                UPDATE \(unsafeRaw: schema).auth_devices
                SET last_active_at = \(bind: observedAt)
                WHERE user_id = \(bind: row.userID)
                  AND device_id = \(bind: deviceUUID)
                  AND (last_active_at IS NULL
                       OR last_active_at < \(bind: activityCutoff))
                """).run()
        }
        return .init(userID: userID, expiresAt: row.expiresAt, credentialControlVersion: row.credentialControlVersion)
    }
}

/// 限制进程内同一设备活跃时间的尽力写入频率。
///
/// 只减少展示元数据的重复更新，不参与认证。跨进程限制仍由数据库 UPDATE 条件保证。
/// 采用 64 个互斥分片避免全局 actor 排队；每个分片每接受 256 次写入清理已过期的设备键。
public final class DeviceActivityWriteGate: Sendable {
    private struct StripeState: Sendable {
        var nextEligibleAt: [DeviceID: Date] = [:]
        var acceptedWrites: UInt64 = 0
    }

    private final class Stripe: Sendable {
        let mutex = Mutex(StripeState())
    }

    private static let stripeCount = 64

    /// 本地写入间隔，初始化时限制为至少一秒；实际截止时间必须通过时间编码检查。
    private let interval: TimeInterval
    /// 按设备标识哈希分片的本地截止时间状态。
    private let stripes: [Stripe]

    /// 创建活跃时间写入门。
    ///
    /// - Parameter interval: 尝试间隔秒数，默认 60，使用 `max(1, interval)` 保存。
    ///
    /// 实际可表示性由每次放行检查负责；此类型不持有数据库写入任务。
    public init(interval: TimeInterval = 60) {
        self.interval = max(1, interval)
        self.stripes = (0..<Self.stripeCount).map { _ in Stripe() }
    }

    /// 判断并记录设备本次活跃时间是否可尝试写入。
    ///
    /// - Parameters:
    ///   - deviceID: 活跃设备。
    ///   - now: 此次认证观察到的时间。
    /// - Returns: 截止时间可表示且设备已到可写时间时返回 `true`；无效时间或间隔未到时返回 `false`。
    ///
    /// 放行时先推进本地截止时间，后续数据库失败不会自动撤销该推进。时钟回拨可能延长已有截止时间前的抑制期。
    /// 无效时间不会覆盖原有截止时间，避免影响时钟恢复后的处理。
    public func shouldWrite(deviceID: DeviceID, at now: Date) -> Bool {
        // 时钟故障不能用不可用的截止时间替代下一次合格写入，
        // 否则恢复后仍会持续抑制活动记录。
        guard let nextWriteAt = postgresFutureTimestamp(now: now, interval: interval) else {
            return false
        }
        return stripes[Self.stripeIndex(for: deviceID)].mutex.withLock { state in
            if let nextEligible = state.nextEligibleAt[deviceID], nextEligible > now {
                return false
            }
            state.nextEligibleAt[deviceID] = nextWriteAt
            state.acceptedWrites &+= 1
            if state.acceptedWrites.isMultiple(of: 256) {
                state.nextEligibleAt = state.nextEligibleAt.filter { $0.value > now }
            }
            return true
        }
    }

    private static func stripeIndex(for deviceID: DeviceID) -> Int {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in deviceID.rawValue.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return Int(hash & 63)
    }
}

/// 认证联表查询的最小结果投影，保持用户与最早期限来自同一次读取。
private struct AuthenticatedSessionRow: Decodable {
    /// 令牌关联的持久化用户身份。
    let userID: UUID
    /// 令牌到期时间与设备会话到期时间中的较早值。
    let expiresAt: Date
    let credentialControlVersion: Int64
    let lastActiveAt: Date?
    /// 把 Swift 属性映射到认证 SQL 查询列名。
    enum CodingKeys: String, CodingKey { case userID = "user_id", expiresAt = "expires_at", credentialControlVersion = "credential_control_version", lastActiveAt = "last_active_at" }
}
