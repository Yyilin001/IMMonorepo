import IMServerContracts
import FluentKit
import Foundation
import IMCore
import SQLKit
import Synchronization

/// 通过无状态 HMAC-SHA256 会话票据与内存撤销地板缓存完成零热查询认证。
///
/// 用户身份、设备绑定与有效期由恒定时间验签后的票据声明确定；撤销状态、停用状态与特殊账号隔离
/// 由进程内单飞引导并按时间窗增量刷新的 `SessionRevocationFloorCache` 判定。认证完成后再次校验服务器时钟，
/// 排除等待期间已到期的票据。设备活跃时间属于尽力更新的展示元数据，按每设备 60 秒节流且不参与认证决定。
public struct PostgresGatewayAuthenticator: GatewayAuthenticator {
    /// 撤销增量刷新与活跃时间尽力更新所需的数据库依赖。
    private let database: any Database
    private let schema: String
    /// 验签会话票据所需的密钥。
    private let tokenKey: AccessTokenHMACKey
    /// 用于认证前后期限检查的时间来源。
    private let now: @Sendable () -> Date
    /// 展示元数据写入的本地节流器。
    private let activityWriteGate: DeviceActivityWriteGate
    /// 内存撤销与控制版本缓存。
    private let revocationCache: SessionRevocationFloorCache
    /// 跨副本撤销增量刷新的最小时间窗。
    private let refreshInterval: Duration

    /// 配置无状态会话票据认证、内存撤销缓存与设备活跃时间的尽力更新。
    ///
    /// - Parameters:
    ///   - database: 支持 SQL 的数据库实现；当前实现把非 SQL 配置报告为未认证。
    ///   - tokenKey: 必须与票据签发时一致的 HMAC 密钥。
    ///   - now: 认证前后读取的可注入服务器时钟。
    ///   - activityWriteGate: 进程内活跃时间写入节流器，默认新建实例。
    ///   - revocationCache: 进程内撤销与控制版本缓存，默认新建实例并自动订阅进程内即时撤销广播。
    ///   - refreshInterval: 撤销增量查询的合并窗口，默认 250 毫秒。
    public init(
        database: any Database,
        tokenKey: AccessTokenHMACKey,
        now: @escaping @Sendable () -> Date = Date.init,
        activityWriteGate: DeviceActivityWriteGate = .init(),
        revocationCache: SessionRevocationFloorCache = .init(),
        refreshInterval: Duration = .milliseconds(250)
    ) {
        self.database = (database as? EventLoopBalancedDatabase)?.usingObservationSource(.authentication) ?? database
        self.schema = "im"
        self.tokenKey = tokenKey
        self.now = now
        self.activityWriteGate = activityWriteGate
        self.revocationCache = revocationCache
        self.refreshInterval = refreshInterval
    }

    public init(
        database: any Database,
        tokenKey: AccessTokenHMACKey,
        schema: String,
        revocationCache: SessionRevocationFloorCache = .init(),
        refreshInterval: Duration = .milliseconds(250)
    ) throws {
        guard schema.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil else {
            throw GatewayAuthenticationError.corruptPersistenceState
        }
        self.database = (database as? EventLoopBalancedDatabase)?.usingObservationSource(.authentication) ?? database
        self.tokenKey = tokenKey
        self.schema = schema
        self.now = Date.init
        self.activityWriteGate = .init()
        self.revocationCache = revocationCache
        self.refreshInterval = refreshInterval
    }

    /// 校验无状态签名会话票据、设备绑定与撤销缓存状态。
    ///
    /// - Parameters:
    ///   - accessToken: 非空 `"imst1."` 签名会话票据。
    ///   - deviceID: 必须可转换为 UUID 且与票据声明一致的设备身份。
    /// - Returns: 经认证的用户身份、票据有效期与当前设备控制版本。
    /// - Throws: 票据无效/过期、设备已吊销、账号停用、特殊账号、空令牌、无效设备格式或非 SQL 数据库配置时抛出未认证错误；
    ///   不可表示时间或损坏的控制版本抛出状态错误；增量缓存刷新失败保留底层数据库错误。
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
        let claims: SessionTicketClaims
        do {
            claims = try SessionTicketCodec.verify(accessToken, key: tokenKey)
        } catch {
            throw GatewayAuthenticationError.unauthenticated
        }
        guard claims.deviceID == deviceID,
              let userUUID = UUID(uuidString: claims.userID.rawValue)
        else {
            throw GatewayAuthenticationError.unauthenticated
        }
        let expiresAt = claims.expiresAt
        guard postgresTimestampCanEncode(expiresAt) else {
            throw GatewayAuthenticationError.corruptPersistenceState
        }
        guard expiresAt > observedAt else {
            throw GatewayAuthenticationError.unauthenticated
        }
        let resolvedControlVersion = try await revocationCache.validateAndResolveControlVersion(
            database: database,
            schema: schema,
            userID: userUUID,
            deviceID: deviceUUID,
            ticketControlVersion: claims.credentialControlVersion,
            refreshInterval: refreshInterval,
            now: observedAt
        )
        let completedAt = now()
        guard postgresTimestampCanEncode(completedAt) else {
            throw GatewayAuthenticationError.corruptPersistenceState
        }
        guard expiresAt > completedAt else {
            throw GatewayAuthenticationError.unauthenticated
        }
        // 此时间戳是展示元数据，不是认证状态。本地门控将每台设备的尽力写入限制为每 60 秒一次；
        // PostgreSQL 条件仍是跨副本正确性边界。
        if let activityCutoff = postgresPastTimestamp(now: observedAt, interval: 60),
           activityWriteGate.shouldWrite(deviceID: deviceID, at: observedAt) {
            try? await database.raw("""
                /* im_gateway_touch_activity */
                UPDATE \(unsafeRaw: schema).auth_devices
                SET last_active_at = \(bind: observedAt)
                WHERE user_id = \(bind: userUUID)
                  AND device_id = \(bind: deviceUUID)
                  AND (last_active_at IS NULL
                       OR last_active_at < \(bind: activityCutoff))
                """).run()
        }
        return .init(
            userID: claims.userID,
            expiresAt: expiresAt,
            credentialControlVersion: resolvedControlVersion
        )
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
