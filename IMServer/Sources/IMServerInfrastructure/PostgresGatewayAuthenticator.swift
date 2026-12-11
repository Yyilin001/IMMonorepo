import IMServerContracts
import FluentKit
import Foundation
import IMCore
import Logging
import SQLKit
import Synchronization

/// 通过无状态 HMAC-SHA256 会话票据与内存撤销地板缓存完成零热查询认证。
///
/// 用户身份、设备绑定与有效期由恒定时间验签后的票据声明确定；撤销状态、停用状态与特殊账号隔离
/// 由进程内单飞引导并按时间窗增量刷新的 `SessionRevocationFloorCache` 判定。认证完成后再次校验服务器时钟，
/// 排除等待期间已到期的票据。设备活跃时间属于尽力更新的展示元数据，按每设备 60 秒节流并通过后台批量合并器异步写入，
/// 不阻塞认证热路径也不参与认证决定。
public struct PostgresGatewayAuthenticator: GatewayAuthenticator {
    /// 撤销增量刷新与活跃时间尽力更新所需的数据库依赖。
    private let database: any Database
    private let schema: String
    /// 验签会话票据所需的密钥列表（主签发密钥优先，随后为轮换过渡期的旧验证密钥）。
    private let verificationKeys: [AccessTokenHMACKey]
    /// 用于认证前后期限检查的时间来源。
    private let now: @Sendable () -> Date
    /// 展示元数据写入的本地节流器。
    private let activityWriteGate: DeviceActivityWriteGate
    /// 展示元数据异步批量合并写入器。
    private let activityFlusher: DeviceActivityBatchFlusher
    /// 内存撤销与控制版本缓存。
    private let revocationCache: SessionRevocationFloorCache
    /// 跨副本撤销增量刷新的最小时间窗。
    private let refreshInterval: Duration

    /// 配置无状态会话票据认证、内存撤销缓存与设备活跃时间的尽力更新。
    ///
    /// - Parameters:
    ///   - database: 支持 SQL 的数据库实现；当前实现把非 SQL 配置报告为未认证。
    ///   - tokenKey: 主签发 HMAC 密钥。
    ///   - verificationKeys: 密钥轮换过渡期保留的旧验证密钥列表，默认为空。
    ///   - now: 认证前后读取的可注入服务器时钟。
    ///   - activityWriteGate: 进程内活跃时间写入节流器，默认新建实例。
    ///   - activityFlusher: 进程内活跃时间异步批量写入器，默认新建实例。
    ///   - revocationCache: 进程内撤销与控制版本缓存，默认新建实例并自动订阅进程内即时撤销广播。
    ///   - refreshInterval: 撤销增量查询的合并窗口，默认 250 毫秒。
    public init(
        database: any Database,
        tokenKey: AccessTokenHMACKey,
        verificationKeys: [AccessTokenHMACKey] = [],
        now: @escaping @Sendable () -> Date = Date.init,
        activityWriteGate: DeviceActivityWriteGate = .init(),
        activityFlusher: DeviceActivityBatchFlusher = .init(),
        revocationCache: SessionRevocationFloorCache = .init(),
        refreshInterval: Duration = .milliseconds(250)
    ) {
        self.database = (database as? EventLoopBalancedDatabase)?.usingObservationSource(.authentication) ?? database
        self.schema = "im"
        self.verificationKeys = [tokenKey] + verificationKeys
        self.now = now
        self.activityWriteGate = activityWriteGate
        self.activityFlusher = activityFlusher
        self.revocationCache = revocationCache
        self.refreshInterval = refreshInterval
    }

    public init(
        database: any Database,
        tokenKey: AccessTokenHMACKey,
        verificationKeys: [AccessTokenHMACKey] = [],
        schema: String,
        activityFlusher: DeviceActivityBatchFlusher = .init(),
        revocationCache: SessionRevocationFloorCache = .init(),
        refreshInterval: Duration = .milliseconds(250)
    ) throws {
        guard schema.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil else {
            throw GatewayAuthenticationError.corruptPersistenceState
        }
        self.database = (database as? EventLoopBalancedDatabase)?.usingObservationSource(.authentication) ?? database
        self.verificationKeys = [tokenKey] + verificationKeys
        self.schema = schema
        self.now = Date.init
        self.activityWriteGate = .init()
        self.activityFlusher = activityFlusher
        self.revocationCache = revocationCache
        self.refreshInterval = refreshInterval
    }

    /// 供测试等待所有已入队的设备活跃时间批次写入完成。
    public func flushActivityForTesting() async {
        await activityFlusher.flushForTesting()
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
            claims = try SessionTicketCodec.verify(accessToken, keys: verificationKeys)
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
        // 此时间戳是展示元数据，不是认证状态。本地门控将每台设备的尽力写入限制为每 60 秒一次，
        // 并通过有界异步批量合并器在后台刷写；PostgreSQL 条件仍是跨副本正确性边界。
        if postgresPastTimestamp(now: observedAt, interval: 60) != nil,
           activityWriteGate.shouldWrite(deviceID: deviceID, at: observedAt) {
            activityFlusher.enqueue(
                database: database,
                schema: schema,
                userID: userUUID,
                deviceID: deviceUUID,
                lastActiveAt: observedAt
            )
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

/// 异步合并并批量刷写 `auth_devices.last_active_at` 的轻量级有界队列。
///
/// 认证热路径仅在互斥锁下合并入队（同一设备保留最新时间戳，超出容量上限时丢弃最旧条目），
/// 由后台任务按时间窗（默认 250ms）或批次阈值（默认 128 条）通过单条 `unnest(...)` 集合 SQL 批量落库。
public final class DeviceActivityBatchFlusher: Sendable {
    private struct ActivityKey: Hashable, Sendable {
        let userID: UUID
        let deviceID: UUID
    }

    private struct PendingEntry: Sendable {
        let userID: UUID
        let deviceID: UUID
        var lastActiveAt: Date
    }

    private struct DatabaseBox: @unchecked Sendable {
        let database: any SQLDatabase
    }

    private struct State: Sendable {
        var pending: [ActivityKey: PendingEntry] = [:]
        var order: [ActivityKey] = []
        var orderHead: Int = 0
        var database: DatabaseBox?
        var schema: String = "im"
        var isFlushScheduled: Bool = false
        var immediateFlushRequested: Bool = false
        var activeTask: Task<Void, Never>?
        var sleepTask: Task<Void, Never>?
        var flushErrorCount: UInt64 = 0
        var droppedCount: UInt64 = 0
        var flushedBatchCount: UInt64 = 0
    }

    private let maxPendingDevices: Int
    private let maxBatchSize: Int
    private let flushThreshold: Int
    private let flushInterval: Duration
    private let state = Mutex(State())

    public init(
        maxPendingDevices: Int = 65_536,
        maxBatchSize: Int = 256,
        flushThreshold: Int = 128,
        flushInterval: Duration = .milliseconds(250)
    ) {
        self.maxPendingDevices = max(1, maxPendingDevices)
        self.maxBatchSize = max(1, maxBatchSize)
        self.flushThreshold = max(1, min(flushThreshold, self.maxBatchSize))
        self.flushInterval = flushInterval
    }

    deinit {
        let (active, sleep) = state.withLock { state -> (Task<Void, Never>?, Task<Void, Never>?) in
            let tasks = (state.activeTask, state.sleepTask)
            state.activeTask = nil
            state.sleepTask = nil
            state.isFlushScheduled = false
            return tasks
        }
        sleep?.cancel()
        active?.cancel()
    }

    /// 非取消型数据库刷写失败累计次数。
    public var errorCount: UInt64 {
        state.withLock { $0.flushErrorCount }
    }

    /// 因队列达到上限被淘汰的最旧设备条目累计次数。
    public var droppedCount: UInt64 {
        state.withLock { $0.droppedCount }
    }

    /// 已成功刷写的批次数。
    public var flushedBatchCount: UInt64 {
        state.withLock { $0.flushedBatchCount }
    }

    /// 当前待刷写的去重设备条目数。
    public var pendingCount: Int {
        state.withLock { $0.pending.count }
    }

    /// 将设备活跃时间戳合并入队，必要时启动或唤醒后台刷写任务。
    public func enqueue(
        database: any SQLDatabase,
        schema: String,
        userID: UUID,
        deviceID: UUID,
        lastActiveAt: Date
    ) {
        var sleepToCancel: Task<Void, Never>?
        state.withLock { state in
            state.database = DatabaseBox(database: database)
            state.schema = schema
            let key = ActivityKey(userID: userID, deviceID: deviceID)
            if var existing = state.pending[key] {
                if lastActiveAt > existing.lastActiveAt {
                    existing.lastActiveAt = lastActiveAt
                    state.pending[key] = existing
                }
            } else {
                while state.pending.count >= maxPendingDevices {
                    guard let evicted = Self.popOldestKey(from: &state) else { break }
                    if state.pending.removeValue(forKey: evicted) != nil {
                        state.droppedCount &+= 1
                    }
                }
                state.pending[key] = PendingEntry(
                    userID: userID,
                    deviceID: deviceID,
                    lastActiveAt: lastActiveAt
                )
                state.order.append(key)
            }

            if !state.isFlushScheduled {
                state.isFlushScheduled = true
                state.activeTask = Task.detached(priority: .utility) { [weak self] in
                    await self?.runFlushLoop()
                }
            } else if state.pending.count >= flushThreshold {
                sleepToCancel = state.sleepTask
                state.sleepTask = nil
            }
        }
        sleepToCancel?.cancel()
    }

    /// 供测试同步排空所有已入队批次。
    public func flushForTesting() async {
        let (activeTask, sleepToCancel) = state.withLock { state -> (Task<Void, Never>?, Task<Void, Never>?) in
            state.immediateFlushRequested = true
            let sleep = state.sleepTask
            state.sleepTask = nil
            return (state.activeTask, sleep)
        }
        sleepToCancel?.cancel()
        if let activeTask {
            await activeTask.value
        }
        while let work = drainBatch() {
            await executeBatch(work.entries, database: work.database, schema: work.schema)
        }
    }

    private func runFlushLoop() async {
        while !Task.isCancelled {
            let decision: (shouldExit: Bool, shouldWait: Bool) = state.withLock { state in
                if state.pending.isEmpty {
                    state.isFlushScheduled = false
                    state.activeTask = nil
                    state.sleepTask = nil
                    state.immediateFlushRequested = false
                    return (true, false)
                }
                let wait = state.pending.count < flushThreshold && !state.immediateFlushRequested
                return (false, wait)
            }
            if decision.shouldExit { return }

            if decision.shouldWait {
                let interval = flushInterval
                let sleepTask = Task<Void, Never> {
                    _ = try? await Task.sleep(for: interval)
                }
                let skipWait = state.withLock { state -> Bool in
                    if state.pending.count >= flushThreshold
                        || state.immediateFlushRequested
                        || state.pending.isEmpty {
                        return true
                    }
                    state.sleepTask = sleepTask
                    return false
                }
                if skipWait {
                    sleepTask.cancel()
                } else {
                    await sleepTask.value
                    state.withLock { state in
                        if state.sleepTask == sleepTask {
                            state.sleepTask = nil
                        }
                    }
                }
            }

            guard let work = drainBatch() else {
                let shouldExit = state.withLock { state -> Bool in
                    if state.pending.isEmpty {
                        state.isFlushScheduled = false
                        state.activeTask = nil
                        state.sleepTask = nil
                        state.immediateFlushRequested = false
                        return true
                    }
                    return false
                }
                if shouldExit { return }
                continue
            }

            await executeBatch(work.entries, database: work.database, schema: work.schema)
        }

        state.withLock { state in
            state.isFlushScheduled = false
            state.activeTask = nil
            state.sleepTask = nil
            state.immediateFlushRequested = false
        }
    }

    private func drainBatch() -> (entries: [PendingEntry], database: any SQLDatabase, schema: String)? {
        state.withLock { state in
            guard !state.pending.isEmpty, let dbBox = state.database else {
                return nil
            }
            var entries: [PendingEntry] = []
            entries.reserveCapacity(min(state.pending.count, maxBatchSize))
            while entries.count < maxBatchSize, let key = Self.popOldestKey(from: &state) {
                if let entry = state.pending.removeValue(forKey: key) {
                    entries.append(entry)
                }
            }
            if state.pending.isEmpty {
                state.order.removeAll(keepingCapacity: true)
                state.orderHead = 0
                state.immediateFlushRequested = false
            }
            guard !entries.isEmpty else { return nil }
            return (entries, dbBox.database, state.schema)
        }
    }

    private func executeBatch(_ entries: [PendingEntry], database: any SQLDatabase, schema: String) async {
        guard !entries.isEmpty else { return }
        let ordered = entries.sorted { lhs, rhs in
            let lu = lhs.userID.uuidString
            let ru = rhs.userID.uuidString
            if lu != ru { return lu < ru }
            return lhs.deviceID.uuidString < rhs.deviceID.uuidString
        }
        let userIDs = ordered.map(\.userID)
        let deviceIDs = ordered.map(\.deviceID)
        let lastActiveAts = ordered.map(\.lastActiveAt)
        do {
            try await database.raw("""
                /* im_gateway_touch_activity */
                UPDATE \(unsafeRaw: schema).auth_devices AS d
                SET last_active_at = GREATEST(d.last_active_at, v.last_active_at)
                FROM unnest(\(bind: userIDs)::uuid[], \(bind: deviceIDs)::uuid[], \(bind: lastActiveAts)::timestamptz[])
                     AS v(user_id, device_id, last_active_at)
                WHERE d.user_id = v.user_id
                  AND d.device_id = v.device_id
                  AND (d.last_active_at IS NULL OR d.last_active_at < v.last_active_at)
                """).run()
            state.withLock { $0.flushedBatchCount &+= 1 }
        } catch is CancellationError {
            return
        } catch {
            state.withLock { $0.flushErrorCount &+= 1 }
            database.logger.warning(
                "Failed to flush coalesced device activity batch",
                metadata: [
                    "schema": "\(schema)",
                    "batch_size": "\(ordered.count)",
                    "error": "\(error)",
                ]
            )
        }
    }

    private static func popOldestKey(from state: inout State) -> ActivityKey? {
        guard state.orderHead < state.order.count else {
            state.order.removeAll(keepingCapacity: true)
            state.orderHead = 0
            return nil
        }
        let key = state.order[state.orderHead]
        state.orderHead += 1
        if state.orderHead > 1_024 && state.orderHead * 2 >= state.order.count {
            state.order.removeFirst(state.orderHead)
            state.orderHead = 0
        }
        return key
    }
}
