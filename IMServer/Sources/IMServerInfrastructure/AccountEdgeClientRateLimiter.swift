import IMServerContracts
import FluentKit
import Foundation
import IMCore
import SQLKit
import Synchronization


/// 基于 PostgreSQL 的账号边缘限流实现。
///
/// 高基数假名键的回收与请求延迟相互独立，可由多个副本并发执行。
public struct PostgresAccountEdgeClientRateLimiter: AccountEdgeClientRateLimiting, AuthenticatedAccountRateLimiting, Sendable {
    private let database: any Database
    private let policy: AccountEdgeClientRateLimitPolicy
    private let key: AccountEdgeClientRateLimitKey
    private let now: @Sendable () -> Date

    /// 组合数据库、限流预算与假名化密钥。
    ///
    /// - Parameters:
    ///   - database: 存放限流窗口的数据库。
    ///   - policy: 固定窗口预算策略。
    ///   - key: 地址与身份的假名化密钥。
    ///   - now: 可注入的当前时刻读取函数。
    public init(
        database: any Database,
        policy: AccountEdgeClientRateLimitPolicy,
        key: AccountEdgeClientRateLimitKey,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.database = database
        self.policy = policy
        self.key = key
        self.now = now
    }

    /// 按客户端地址消耗一次额度。
    ///
    /// - Parameter address: 已通过边缘校验的客户端地址。
    /// - Returns: 允许或限流结果。
    /// - Throws: 存储不可用或时刻编码失败时抛出
    ///   ``AccountEdgeClientRateLimitError/unavailable``。
    public func consume(
        address: AccountEdgeClientAddress
    ) async throws -> AccountEdgeClientRateLimitResult {
        try await consume(clientKey: key.digest(address), cost: 1)
    }

    /// 按已认证身份与作用域消耗指定代价的额度。
    ///
    /// - Parameters:
    ///   - identity: 已认证连接身份。
    ///   - scope: 计费作用域。
    ///   - cost: 本次消耗的额度，需大于零且不超过窗口上限。
    /// - Returns: 允许或限流结果。
    /// - Throws: 代价越界时抛出
    ///   ``AccountEdgeClientRateLimitError/invalidPolicy``；其余错误同地址计费路径。
    public func consume(
        identity: AuthenticatedConnection,
        scope: String,
        cost: Int
    ) async throws -> AccountEdgeClientRateLimitResult {
        guard cost > 0, cost <= policy.maximumRequests else {
            throw AccountEdgeClientRateLimitError.invalidPolicy
        }
        return try await consume(
            clientKey: key.digest(identity: identity, scope: scope),
            cost: cost
        )
    }

    /// 以假名键执行一次窗口内计费。
    ///
    /// 唯一键冲突时的行锁即是串行化边界：饱和哨兵值只记录拒绝，
    /// 不再额外消耗咨询锁、`SELECT FOR UPDATE` 与单独的更新往返。
    /// 窗口已过期时以本次时刻开启新窗口并把计数重置为本次代价。
    ///
    /// - Parameters:
    ///   - clientKey: 已派生的假名键。
    ///   - cost: 本次消耗的额度。
    /// - Returns: 允许或限流结果。
    /// - Throws: 连接不支持 SQL、窗口起点不可编码或查询无结果时抛出
    ///   ``AccountEdgeClientRateLimitError/unavailable``。
    private func consume(
        clientKey: String,
        cost: Int
    ) async throws -> AccountEdgeClientRateLimitResult {
        guard let sql = database as? any SQLDatabase else {
            throw AccountEdgeClientRateLimitError.unavailable
        }
        let current = now()
        guard let expiredBefore = postgresPastTimestamp(now: current, interval: policy.window) else {
            throw AccountEdgeClientRateLimitError.unavailable
        }
        let maximumBeforeCharge = policy.maximumRequests - cost
        let saturatedCount = policy.maximumRequests + 1
        // 唯一键冲突产生的行锁是串行化边界。达到上限时用哨兵值记录拒绝，
        // 无需咨询锁、SELECT FOR UPDATE 或单独的 UPDATE 往返。
        guard let row = try await sql.raw("""
            INSERT INTO im.account_edge_client_rate_limits AS rate
                (client_key, window_started_at, request_count, updated_at)
            VALUES
                (\(bind: clientKey), \(bind: current), \(bind: cost), \(bind: current))
            ON CONFLICT (client_key) DO UPDATE
            SET window_started_at = CASE
                    WHEN rate.window_started_at <= \(bind: expiredBefore) THEN \(bind: current)
                    ELSE rate.window_started_at
                END,
                request_count = CASE
                    WHEN rate.window_started_at <= \(bind: expiredBefore) THEN \(bind: cost)
                    WHEN rate.request_count <= \(bind: maximumBeforeCharge)
                        THEN rate.request_count + \(bind: cost)
                    ELSE \(bind: saturatedCount)
                END,
                updated_at = \(bind: current)
            RETURNING window_started_at, request_count
            """).first(decoding: RateLimitRow.self)
        else { throw AccountEdgeClientRateLimitError.unavailable }

        guard row.requestCount <= policy.maximumRequests else {
            guard let retryAfter = rateLimitRetryAfterSeconds(
                windowStartedAt: row.windowStartedAt, now: current, window: policy.window
            ) else { throw AccountEdgeClientRateLimitError.unavailable }
            return .rateLimited(
                retryAfterSeconds: retryAfter
            )
        }
        return .allowed
    }

    /// 回收已过期的假名键。
    ///
    /// 回收与请求延迟相互独立，多个副本可安全并行执行这一有界扫描。
    ///
    /// - Parameter limit: 本轮最多删除的键数量，需大于零。
    /// - Returns: 实际删除的键数量。
    /// - Throws: 上限非正、连接不支持 SQL 或窗口起点不可编码时抛出
    ///   ``AccountEdgeClientRateLimitError/unavailable``。
    @discardableResult
    public func purgeExpired(limit: Int) async throws -> Int {
        guard limit > 0 else {
            throw AccountEdgeClientRateLimitError.unavailable
        }
        guard let expiredBefore = postgresPastTimestamp(now: now(), interval: policy.window) else {
            throw AccountEdgeClientRateLimitError.unavailable
        }
        let statement: SQLQueryString = """
            WITH expired AS (
                SELECT client_key
                FROM im.account_edge_client_rate_limits
                WHERE updated_at < \(bind: expiredBefore)
                ORDER BY updated_at
                LIMIT \(bind: limit)
                FOR UPDATE SKIP LOCKED
            ), deleted AS (
                DELETE FROM im.account_edge_client_rate_limits AS rate
                USING expired
                WHERE rate.client_key = expired.client_key
                RETURNING 1
            )
            SELECT COUNT(*)::bigint AS value FROM deleted
            """
        return try await withBoundedPostgresStatement(database: database, deadline: .now + .seconds(10)) { sql in
            let row = try await sql.raw(statement).first(decoding: RateLimitCountRow.self)
            return Int(row?.value ?? 0)
        }
    }
}

private struct RateLimitRow: Decodable {
    let requestCount: Int
    let windowStartedAt: PersistenceTimestamp

    enum CodingKeys: String, CodingKey {
        case requestCount = "request_count"
        case windowStartedAt = "window_started_at"
    }
}

private struct RateLimitCountRow: Decodable { let value: Int64 }

/// 进程内 64 分片账号边缘与已认证请求固定窗口限流实现。
///
/// 采用与 ``PostgresAccountEdgeClientRateLimiter`` 一致的固定窗口语义、截止时刻校验及
/// 饱和重试秒数计算；每个分片独立限制最大键数并淘汰最久未更新的条目。
public final class InMemoryAccountEdgeClientRateLimiter: AccountEdgeClientRateLimiting, AuthenticatedAccountRateLimiting, Sendable {
    private struct Entry: Sendable {
        var windowStartedAt: PersistenceTimestamp
        var requestCount: Int
        var updatedAt: PersistenceTimestamp
    }

    private struct StripeState: Sendable {
        var entries: [String: Entry] = [:]
        var operations: UInt64 = 0

        @discardableResult
        mutating func pruneExpired(expiredCutoff: PersistenceTimestamp) -> Int {
            let before = entries.count
            entries = entries.filter { $0.value.windowStartedAt.microseconds > expiredCutoff.microseconds }
            return before - entries.count
        }

        mutating func evictOldest() {
            guard let oldest = entries.min(by: { lhs, rhs in
                if lhs.value.updatedAt.microseconds == rhs.value.updatedAt.microseconds {
                    return lhs.key < rhs.key
                }
                return lhs.value.updatedAt.microseconds < rhs.value.updatedAt.microseconds
            }) else {
                return
            }
            entries.removeValue(forKey: oldest.key)
        }
    }

    private final class Stripe: Sendable {
        let mutex = Mutex(StripeState())
    }

    private static let stripeCount = 64

    private let policy: AccountEdgeClientRateLimitPolicy
    private let key: AccountEdgeClientRateLimitKey
    private let maximumKeysPerStripe: Int
    private let now: @Sendable () -> Date
    private let stripes: [Stripe]

    /// 组合限流预算、假名化密钥与每个分片的内存容量上限。
    ///
    /// - Parameters:
    ///   - policy: 固定窗口预算策略。
    ///   - key: 地址与身份的假名化密钥。
    ///   - maximumKeysPerStripe: 每个分片最多保留的键数量，至少为 64。
    ///   - now: 可注入的当前时刻读取函数。
    public init(
        policy: AccountEdgeClientRateLimitPolicy,
        key: AccountEdgeClientRateLimitKey,
        maximumKeysPerStripe: Int = 4_096,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.policy = policy
        self.key = key
        self.maximumKeysPerStripe = max(64, maximumKeysPerStripe)
        self.now = now
        self.stripes = (0..<Self.stripeCount).map { _ in Stripe() }
    }

    /// 按客户端地址消耗一次额度。
    public func consume(
        address: AccountEdgeClientAddress
    ) async throws -> AccountEdgeClientRateLimitResult {
        try consumeSync(clientKey: key.digest(address), cost: 1)
    }

    /// 按已认证身份与作用域消耗指定代价的额度。
    public func consume(
        identity: AuthenticatedConnection,
        scope: String,
        cost: Int
    ) async throws -> AccountEdgeClientRateLimitResult {
        guard cost > 0, cost <= policy.maximumRequests else {
            throw AccountEdgeClientRateLimitError.invalidPolicy
        }
        return try consumeSync(
            clientKey: try key.digest(identity: identity, scope: scope),
            cost: cost
        )
    }

    /// 主动回收所有分片中已过期的窗口键。
    ///
    /// - Returns: 实际删除的过期键数量；若当前时钟无法编码为合法窗口截止点则返回 0。
    @discardableResult
    public func purgeExpired() -> Int {
        let current = now()
        guard let expiredBefore = postgresPastTimestamp(now: current, interval: policy.window),
              let expiredCutoff = try? PersistenceTimestamp(date: expiredBefore)
        else {
            return 0
        }
        var removed = 0
        for stripe in stripes {
            removed += stripe.mutex.withLock { state in
                state.pruneExpired(expiredCutoff: expiredCutoff)
            }
        }
        return removed
    }

    var trackedKeyCount: Int {
        stripes.reduce(0) { total, stripe in
            total + stripe.mutex.withLock { $0.entries.count }
        }
    }

    private func consumeSync(
        clientKey: String,
        cost: Int
    ) throws -> AccountEdgeClientRateLimitResult {
        let current = now()
        guard let expiredBefore = postgresPastTimestamp(now: current, interval: policy.window),
              let currentTimestamp = try? PersistenceTimestamp(date: current),
              let expiredCutoff = try? PersistenceTimestamp(date: expiredBefore)
        else {
            throw AccountEdgeClientRateLimitError.unavailable
        }
        let maximumBeforeCharge = policy.maximumRequests - cost
        let saturatedCount = policy.maximumRequests + 1
        let maximumKeys = maximumKeysPerStripe
        return try stripes[Self.stripeIndex(for: clientKey)].mutex.withLock { state in
            state.operations &+= 1
            if state.operations.isMultiple(of: 256) {
                state.pruneExpired(expiredCutoff: expiredCutoff)
            }
            if var entry = state.entries[clientKey] {
                if entry.windowStartedAt.microseconds <= expiredCutoff.microseconds {
                    state.entries[clientKey] = Entry(
                        windowStartedAt: currentTimestamp,
                        requestCount: cost,
                        updatedAt: currentTimestamp
                    )
                    return .allowed
                }
                if entry.requestCount <= maximumBeforeCharge {
                    entry.requestCount += cost
                    entry.updatedAt = currentTimestamp
                    state.entries[clientKey] = entry
                    return .allowed
                }
                entry.requestCount = saturatedCount
                entry.updatedAt = currentTimestamp
                state.entries[clientKey] = entry
                guard let retryAfter = rateLimitRetryAfterSeconds(
                    windowStartedAt: entry.windowStartedAt,
                    now: current,
                    window: policy.window
                ) else {
                    throw AccountEdgeClientRateLimitError.unavailable
                }
                return .rateLimited(retryAfterSeconds: retryAfter)
            }
            if state.entries.count >= maximumKeys {
                state.pruneExpired(expiredCutoff: expiredCutoff)
                while state.entries.count >= maximumKeys {
                    state.evictOldest()
                }
            }
            state.entries[clientKey] = Entry(
                windowStartedAt: currentTimestamp,
                requestCount: cost,
                updatedAt: currentTimestamp
            )
            return .allowed
        }
    }

    private static func stripeIndex(for clientKey: String) -> Int {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in clientKey.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return Int(hash & 63)
    }
}
