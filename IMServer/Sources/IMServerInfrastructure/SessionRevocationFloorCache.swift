import Foundation
import IMCore
import IMServerContracts
import SQLKit
import Synchronization

/// 网关无状态票据认证的内存撤销与控制版本缓存。
///
/// 首次认证执行单飞（single-flight）引导加载；在 `refreshInterval` 窗口内所有认证请求
/// 完全通过内存 `Mutex` 命中（0 次 SQL 查询）。跨窗口时合并执行单次增量刷新，仅拉取新增的
/// `device_revocation_events`、`account_disables` 与激活态 `special_accounts`。
/// 同进程内的设备吊销、密码修改与账号停用通过静态/实例钩子在 0 纳秒内即时生效。
public final class SessionRevocationFloorCache: Sendable {
    public static let defaultRevocationRetentionWindow: TimeInterval = 3_600
    public static let shared = SessionRevocationFloorCache()

    private struct WeakCacheBox: @unchecked Sendable {
        weak var value: SessionRevocationFloorCache?
    }

    private static let liveCaches = Mutex<[ObjectIdentifier: WeakCacheBox]>([:])

    private struct DeviceKey: Hashable, Sendable {
        let userID: UUID
        let deviceID: UUID
    }

    private struct ControlVersionEntry: Sendable {
        let version: Int64
        let updatedAt: Date
    }

    private struct ControlVersionCursor: Sendable {
        let updatedAt: Date
        let userID: UUID
        let deviceID: UUID

        func isBefore(_ other: ControlVersionCursor) -> Bool {
            if updatedAt != other.updatedAt {
                return updatedAt < other.updatedAt
            }
            let lhsUser = userID.uuidString.lowercased()
            let rhsUser = other.userID.uuidString.lowercased()
            if lhsUser != rhsUser {
                return lhsUser < rhsUser
            }
            return deviceID.uuidString.lowercased() < other.deviceID.uuidString.lowercased()
        }
    }

    private struct SchemaState: Sendable {
        var bootstrapped = false
        var nextRefreshAt: ContinuousClock.Instant = .now
        var refreshGeneration: UInt64 = 0
        var refreshInFlight: Task<Void, any Error>?
        var maxRevocationEventID: Int64 = 0
        var lastControlVersionCursor: ControlVersionCursor?
        var lastDisabledSnapshotSequence: UInt64 = 0
        var disabledUsers: Set<UUID> = []
        var activeSpecialAccounts: Set<UUID> = []
        var revokedDevices: [UUID: Date] = [:]
        var deviceControlVersions: [DeviceKey: ControlVersionEntry] = [:]
        var knownDevicesByUser: [UUID: Set<UUID>] = [:]
    }

    private struct Store: Sendable {
        var schemas: [String: SchemaState] = [:]
        var localMutationSequence: UInt64 = 0
        var inProcessDisabledUsers: [UUID: UInt64] = [:]
        var inProcessRevokedDevices: [UUID: Date] = [:]
        var inProcessControlVersions: [DeviceKey: ControlVersionEntry] = [:]
        var sqlRefreshCount: Int = 0
    }

    private let revocationRetentionWindow: TimeInterval
    private let now: @Sendable () -> Date
    private let state = Mutex(Store())

    public init(
        revocationRetentionWindow: TimeInterval = SessionRevocationFloorCache.defaultRevocationRetentionWindow,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.revocationRetentionWindow = max(
            1,
            revocationRetentionWindow.isFinite
                ? revocationRetentionWindow
                : Self.defaultRevocationRetentionWindow
        )
        self.now = now
        let id = ObjectIdentifier(self)
        let box = WeakCacheBox(value: self)
        Self.liveCaches.withLock { caches in
            caches[id] = box
        }
    }

    deinit {
        let id = ObjectIdentifier(self)
        _ = Self.liveCaches.withLock { caches in
            caches.removeValue(forKey: id)
        }
    }

    /// 供测试验证热路径 0-DB 命中的 SQL 刷新总次数。
    package var sqlRefreshCount: Int {
        state.withLock { $0.sqlRefreshCount }
    }

    package func trackedRevokedDeviceCountForTesting(schema: String = "im") -> Int {
        state.withLock { $0.schemas[schema]?.revokedDevices.count ?? 0 }
    }

    package func trackedDisabledUserCountForTesting(schema: String = "im") -> Int {
        state.withLock { $0.schemas[schema]?.disabledUsers.count ?? 0 }
    }

    package func trackedKnownDeviceCountForTesting(schema: String = "im") -> Int {
        state.withLock { store in
            store.schemas[schema]?.knownDevicesByUser.values.reduce(0) { $0 + $1.count } ?? 0
        }
    }

    package func cachedControlVersionForTesting(
        schema: String = "im",
        userID: UUID,
        deviceID: UUID
    ) -> Int64? {
        let key = DeviceKey(userID: userID, deviceID: deviceID)
        return state.withLock { $0.schemas[schema]?.deviceControlVersions[key]?.version }
    }

    // MARK: - 进程内 0-ns 即时撤销与控制版本通知

    public static func recordDeviceRevoked(deviceID: UUID) {
        broadcast { $0.applyDeviceRevoked(deviceID: deviceID) }
    }

    package static func recordDevicesRevoked(_ deviceIDs: some Sequence<UUID>) {
        let ids = Array(deviceIDs)
        guard !ids.isEmpty else { return }
        broadcast { $0.applyDevicesRevoked(ids) }
    }

    public static func recordUserDevicesRevoked(userID: UUID, deviceIDs: [UUID] = []) {
        broadcast { $0.applyUserDevicesRevoked(userID: userID, deviceIDs: deviceIDs) }
    }

    public static func recordAccountDisabled(userID: UUID, deviceIDs: [UUID] = []) {
        broadcast { $0.applyAccountDisabled(userID: userID, deviceIDs: deviceIDs) }
    }

    package static func recordControlVersion(userID: UUID, deviceID: UUID, controlVersion: Int64) {
        guard controlVersion >= 0 else { return }
        broadcast { $0.applyControlVersion(userID: userID, deviceID: deviceID, controlVersion: controlVersion) }
    }

    /// 标记所有存活缓存实例在下一次认证时立即拉取一次增量状态（事务回滚安全）。
    package static func scheduleImmediateRefresh() {
        broadcast { $0.applyScheduleImmediateRefresh() }
    }

    public func recordDeviceRevoked(deviceID: UUID) {
        applyDeviceRevoked(deviceID: deviceID)
    }

    public func recordUserDevicesRevoked(userID: UUID, deviceIDs: [UUID] = []) {
        applyUserDevicesRevoked(userID: userID, deviceIDs: deviceIDs)
    }

    public func recordAccountDisabled(userID: UUID, deviceIDs: [UUID] = []) {
        applyAccountDisabled(userID: userID, deviceIDs: deviceIDs)
    }

    private static func broadcast(_ body: (SessionRevocationFloorCache) -> Void) {
        let targets: [SessionRevocationFloorCache] = liveCaches.withLock { caches in
            var active: [SessionRevocationFloorCache] = []
            var dead: [ObjectIdentifier] = []
            for (id, box) in caches {
                if let instance = box.value {
                    active.append(instance)
                } else {
                    dead.append(id)
                }
            }
            for id in dead {
                caches.removeValue(forKey: id)
            }
            return active
        }
        for target in targets {
            body(target)
        }
    }

    private static func recordRevocationTimestamp(
        _ deviceID: UUID,
        at revokedAt: Date,
        into map: inout [UUID: Date]
    ) {
        if let existing = map[deviceID] {
            if revokedAt > existing {
                map[deviceID] = revokedAt
            }
        } else {
            map[deviceID] = revokedAt
        }
    }

    private func applyDeviceRevoked(deviceID: UUID) {
        let revokedAt = now()
        state.withLock { store in
            Self.recordRevocationTimestamp(deviceID, at: revokedAt, into: &store.inProcessRevokedDevices)
            for schema in store.schemas.keys {
                if var schemaState = store.schemas[schema] {
                    Self.recordRevocationTimestamp(deviceID, at: revokedAt, into: &schemaState.revokedDevices)
                    store.schemas[schema] = schemaState
                }
            }
        }
    }

    private func applyDevicesRevoked(_ deviceIDs: [UUID]) {
        let revokedAt = now()
        state.withLock { store in
            for deviceID in deviceIDs {
                Self.recordRevocationTimestamp(deviceID, at: revokedAt, into: &store.inProcessRevokedDevices)
            }
            for schema in store.schemas.keys {
                guard var schemaState = store.schemas[schema] else { continue }
                for deviceID in deviceIDs {
                    Self.recordRevocationTimestamp(deviceID, at: revokedAt, into: &schemaState.revokedDevices)
                }
                store.schemas[schema] = schemaState
            }
        }
    }

    private func applyUserDevicesRevoked(userID: UUID, deviceIDs: [UUID]) {
        let monotonicNow = ContinuousClock.now
        let revokedAt = now()
        state.withLock { store in
            for deviceID in deviceIDs {
                Self.recordRevocationTimestamp(deviceID, at: revokedAt, into: &store.inProcessRevokedDevices)
            }
            for schema in store.schemas.keys {
                guard var schemaState = store.schemas[schema] else { continue }
                for deviceID in deviceIDs {
                    Self.recordRevocationTimestamp(deviceID, at: revokedAt, into: &schemaState.revokedDevices)
                }
                if let known = schemaState.knownDevicesByUser[userID] {
                    for deviceID in known {
                        Self.recordRevocationTimestamp(deviceID, at: revokedAt, into: &schemaState.revokedDevices)
                    }
                }
                if deviceIDs.isEmpty {
                    schemaState.refreshGeneration &+= 1
                    schemaState.nextRefreshAt = monotonicNow
                }
                store.schemas[schema] = schemaState
            }
        }
    }

    private func applyAccountDisabled(userID: UUID, deviceIDs: [UUID]) {
        let revokedAt = now()
        state.withLock { store in
            store.localMutationSequence &+= 1
            let seq = store.localMutationSequence
            store.inProcessDisabledUsers[userID] = seq
            for deviceID in deviceIDs {
                Self.recordRevocationTimestamp(deviceID, at: revokedAt, into: &store.inProcessRevokedDevices)
            }
            for schema in store.schemas.keys {
                guard var schemaState = store.schemas[schema] else { continue }
                schemaState.disabledUsers.insert(userID)
                for deviceID in deviceIDs {
                    Self.recordRevocationTimestamp(deviceID, at: revokedAt, into: &schemaState.revokedDevices)
                }
                if let known = schemaState.knownDevicesByUser[userID] {
                    for deviceID in known {
                        Self.recordRevocationTimestamp(deviceID, at: revokedAt, into: &schemaState.revokedDevices)
                    }
                }
                store.schemas[schema] = schemaState
            }
        }
    }

    private func applyControlVersion(userID: UUID, deviceID: UUID, controlVersion: Int64) {
        let key = DeviceKey(userID: userID, deviceID: deviceID)
        let updatedAt = now()
        state.withLock { store in
            let current = store.inProcessControlVersions[key]
            if current == nil || controlVersion > current!.version || (controlVersion == current!.version && updatedAt > current!.updatedAt) {
                store.inProcessControlVersions[key] = ControlVersionEntry(version: controlVersion, updatedAt: updatedAt)
            }
            for schema in store.schemas.keys {
                guard var schemaState = store.schemas[schema] else { continue }
                schemaState.knownDevicesByUser[userID, default: []].insert(deviceID)
                let floor = schemaState.deviceControlVersions[key]
                if floor == nil || controlVersion > floor!.version || (controlVersion == floor!.version && updatedAt > floor!.updatedAt) {
                    schemaState.deviceControlVersions[key] = ControlVersionEntry(version: controlVersion, updatedAt: updatedAt)
                }
                store.schemas[schema] = schemaState
            }
        }
    }

    private func applyScheduleImmediateRefresh() {
        let now = ContinuousClock.now
        state.withLock { store in
            for schema in store.schemas.keys {
                store.schemas[schema]?.refreshGeneration &+= 1
                store.schemas[schema]?.nextRefreshAt = now
            }
        }
    }

    // MARK: - 热路径校验与单飞增量刷新

    package func validateAndResolveControlVersion(
        database: any SQLDatabase,
        schema: String,
        userID: UUID,
        deviceID: UUID,
        ticketControlVersion: Int64,
        refreshInterval: Duration,
        now referenceDate: Date? = nil
    ) async throws -> Int64 {
        try await ensureFresh(
            database: database,
            schema: schema,
            refreshInterval: refreshInterval,
            referenceDate: referenceDate
        )
        let key = DeviceKey(userID: userID, deviceID: deviceID)
        return try state.withLock { store in
            guard let schemaState = store.schemas[schema], schemaState.bootstrapped else {
                throw GatewayAuthenticationError.corruptPersistenceState
            }
            if schemaState.disabledUsers.contains(userID)
                || schemaState.activeSpecialAccounts.contains(userID)
                || schemaState.revokedDevices[deviceID] != nil
                || store.inProcessRevokedDevices[deviceID] != nil
            {
                throw GatewayAuthenticationError.unauthenticated
            }
            let cachedVersion = max(
                schemaState.deviceControlVersions[key]?.version ?? 0,
                store.inProcessControlVersions[key]?.version ?? 0
            )
            guard cachedVersion >= 0, ticketControlVersion >= 0 else {
                throw GatewayAuthenticationError.corruptPersistenceState
            }
            return max(ticketControlVersion, cachedVersion)
        }
    }

    private func ensureFresh(
        database: any SQLDatabase,
        schema: String,
        refreshInterval: Duration,
        referenceDate: Date?
    ) async throws {
        let inFlightTask: Task<Void, any Error>? = state.withLock { store in
            let now = ContinuousClock.now
            var schemaState = store.schemas[schema] ?? SchemaState()
            if schemaState.bootstrapped && refreshInterval > .zero && now < schemaState.nextRefreshAt {
                return nil
            }
            if let existing = schemaState.refreshInFlight {
                return existing
            }
            let isBootstrap = !schemaState.bootstrapped
            let lastEventID = schemaState.maxRevocationEventID
            let lastControlVersionCursor = schemaState.lastControlVersionCursor
            let snapshotLocalSequence = store.localMutationSequence
            schemaState.refreshGeneration &+= 1
            let generation = schemaState.refreshGeneration
            let task = Task<Void, any Error> {
                try await self.performRefresh(
                    database: database,
                    schema: schema,
                    isBootstrap: isBootstrap,
                    lastEventID: lastEventID,
                    lastControlVersionCursor: lastControlVersionCursor,
                    snapshotLocalSequence: snapshotLocalSequence,
                    generation: generation,
                    refreshInterval: refreshInterval,
                    referenceDate: referenceDate
                )
            }
            schemaState.refreshInFlight = task
            store.schemas[schema] = schemaState
            return task
        }
        if let inFlightTask {
            try await inFlightTask.value
        }
    }

    private func performRefresh(
        database: any SQLDatabase,
        schema: String,
        isBootstrap: Bool,
        lastEventID: Int64,
        lastControlVersionCursor: ControlVersionCursor?,
        snapshotLocalSequence: UInt64,
        generation: UInt64,
        refreshInterval: Duration,
        referenceDate: Date?
    ) async throws {
        do {
            let wallNow = referenceDate ?? now()
            guard postgresTimestampCanEncode(wallNow) else {
                throw GatewayAuthenticationError.corruptPersistenceState
            }
            let retentionCutoff = postgresPastTimestamp(
                now: wallNow,
                interval: revocationRetentionWindow
            ) ?? wallNow

            let disableRows = try await database.raw("""
                /* im_gateway_revocation_cache_disables */
                SELECT user_id FROM \(unsafeRaw: schema).account_disables
                """).all(decoding: DisabledUserRow.self)
            let specialRows = try await database.raw("""
                /* im_gateway_revocation_cache_specials */
                SELECT account_user_id FROM \(unsafeRaw: schema).special_accounts
                WHERE status = 'active'
                """).all(decoding: SpecialAccountRow.self)

            let revocationRows: [RevocationEventRow]
            let preRevokedDevices: [RevokedDeviceRow]
            if isBootstrap {
                revocationRows = try await database.raw("""
                    /* im_gateway_revocation_cache_events_bootstrap */
                    SELECT event_id, device_id, created_at FROM \(unsafeRaw: schema).device_revocation_events
                    WHERE created_at >= \(bind: retentionCutoff)
                    ORDER BY event_id
                    """).all(decoding: RevocationEventRow.self)
                preRevokedDevices = try await database.raw("""
                    /* im_gateway_revocation_cache_auth_devices_bootstrap */
                    SELECT device_id, revoked_at FROM \(unsafeRaw: schema).auth_devices
                    WHERE revoked_at IS NOT NULL
                      AND revoked_at >= \(bind: retentionCutoff)
                    """).all(decoding: RevokedDeviceRow.self)
            } else {
                revocationRows = try await database.raw("""
                    /* im_gateway_revocation_cache_events_delta */
                    SELECT event_id, device_id, created_at FROM \(unsafeRaw: schema).device_revocation_events
                    WHERE event_id > \(bind: lastEventID)
                      AND created_at >= \(bind: retentionCutoff)
                    ORDER BY event_id
                    """).all(decoding: RevocationEventRow.self)
                preRevokedDevices = []
            }

            let controlRows: [DeviceControlVersionRow]
            if !isBootstrap, let cursor = lastControlVersionCursor {
                controlRows = try await database.raw("""
                    /* im_gateway_revocation_cache_control_versions_delta */
                    SELECT user_id, device_id, latest_change_version, updated_at
                    FROM \(unsafeRaw: schema).realtime_device_control_versions
                    WHERE updated_at >= \(bind: retentionCutoff)
                      AND (updated_at, user_id, device_id) > (\(bind: cursor.updatedAt), \(bind: cursor.userID), \(bind: cursor.deviceID))
                    ORDER BY updated_at, user_id, device_id
                    """).all(decoding: DeviceControlVersionRow.self)
            } else {
                controlRows = try await database.raw("""
                    /* im_gateway_revocation_cache_control_versions */
                    SELECT user_id, device_id, latest_change_version, updated_at
                    FROM \(unsafeRaw: schema).realtime_device_control_versions
                    WHERE updated_at >= \(bind: retentionCutoff)
                    ORDER BY updated_at, user_id, device_id
                    """).all(decoding: DeviceControlVersionRow.self)
            }

            for row in controlRows where row.latestChangeVersion < 0 {
                throw GatewayAuthenticationError.corruptPersistenceState
            }

            let finishedAt = ContinuousClock.now
            state.withLock { store in
                store.sqlRefreshCount += 1
                var schemaState = store.schemas[schema] ?? SchemaState()

                // 以数据库快照替换 disabledUsers（支持账号重新启用后收缩），
                // 同时保留快照开始后发生的进程内即时停用通知，避免竞态丢写。
                var refreshedDisabled = Set(disableRows.map(\.userID))
                for (userID, seq) in store.inProcessDisabledUsers where seq > snapshotLocalSequence {
                    refreshedDisabled.insert(userID)
                }
                schemaState.disabledUsers = refreshedDisabled
                schemaState.lastDisabledSnapshotSequence = max(
                    schemaState.lastDisabledSnapshotSequence,
                    snapshotLocalSequence
                )

                schemaState.activeSpecialAccounts = Set(specialRows.map(\.accountUserID))

                for row in preRevokedDevices where row.revokedAt >= retentionCutoff {
                    Self.recordRevocationTimestamp(row.deviceID, at: row.revokedAt, into: &schemaState.revokedDevices)
                }
                for row in revocationRows {
                    if row.createdAt >= retentionCutoff {
                        Self.recordRevocationTimestamp(row.deviceID, at: row.createdAt, into: &schemaState.revokedDevices)
                    }
                    if row.eventID > schemaState.maxRevocationEventID {
                        schemaState.maxRevocationEventID = row.eventID
                    }
                }
                for (deviceID, revokedAt) in store.inProcessRevokedDevices where revokedAt >= retentionCutoff {
                    Self.recordRevocationTimestamp(deviceID, at: revokedAt, into: &schemaState.revokedDevices)
                }

                // 清理超过保留窗口的已撤销设备与过期控制版本，防止内存无限增长及设备复活。
                schemaState.revokedDevices = schemaState.revokedDevices.filter { $0.value >= retentionCutoff }
                store.inProcessRevokedDevices = store.inProcessRevokedDevices.filter { $0.value >= retentionCutoff }
                schemaState.deviceControlVersions = schemaState.deviceControlVersions.filter { $0.value.updatedAt >= retentionCutoff }
                store.inProcessControlVersions = store.inProcessControlVersions.filter { $0.value.updatedAt >= retentionCutoff }

                for row in controlRows where row.updatedAt >= retentionCutoff {
                    let key = DeviceKey(userID: row.userID, deviceID: row.deviceID)
                    let current = schemaState.deviceControlVersions[key]
                    if current == nil
                        || row.latestChangeVersion > current!.version
                        || (row.latestChangeVersion == current!.version && row.updatedAt > current!.updatedAt)
                    {
                        schemaState.deviceControlVersions[key] = ControlVersionEntry(
                            version: row.latestChangeVersion,
                            updatedAt: row.updatedAt
                        )
                    }
                    let rowCursor = ControlVersionCursor(updatedAt: row.updatedAt, userID: row.userID, deviceID: row.deviceID)
                    if schemaState.lastControlVersionCursor == nil || schemaState.lastControlVersionCursor!.isBefore(rowCursor) {
                        schemaState.lastControlVersionCursor = rowCursor
                    }
                }
                for (key, entry) in store.inProcessControlVersions where entry.updatedAt >= retentionCutoff {
                    let current = schemaState.deviceControlVersions[key]
                    if current == nil
                        || entry.version > current!.version
                        || (entry.version == current!.version && entry.updatedAt > current!.updatedAt)
                    {
                        schemaState.deviceControlVersions[key] = entry
                    }
                }

                // 仅保留仍在保留窗口内存在有效控制版本或活跃撤销记录的设备索引。
                var activeKnownDevices: [UUID: Set<UUID>] = [:]
                for key in schemaState.deviceControlVersions.keys {
                    activeKnownDevices[key.userID, default: []].insert(key.deviceID)
                }
                schemaState.knownDevicesByUser = activeKnownDevices
                schemaState.bootstrapped = true
                schemaState.refreshInFlight = nil
                if schemaState.refreshGeneration == generation {
                    schemaState.nextRefreshAt = finishedAt.advanced(by: refreshInterval)
                } else {
                    schemaState.nextRefreshAt = finishedAt
                }
                store.schemas[schema] = schemaState

                if let minSnapshot = store.schemas.values
                    .filter(\.bootstrapped)
                    .map(\.lastDisabledSnapshotSequence)
                    .min()
                {
                    store.inProcessDisabledUsers = store.inProcessDisabledUsers.filter { $0.value > minSnapshot }
                }
            }
        } catch {
            state.withLock { store in
                store.schemas[schema]?.refreshInFlight = nil
            }
            throw error
        }
    }
}

private struct DisabledUserRow: Decodable {
    let userID: UUID
    enum CodingKeys: String, CodingKey { case userID = "user_id" }
}

private struct SpecialAccountRow: Decodable {
    let accountUserID: UUID
    enum CodingKeys: String, CodingKey { case accountUserID = "account_user_id" }
}

private struct RevocationEventRow: Decodable {
    let eventID: Int64
    let deviceID: UUID
    let createdAt: Date
    enum CodingKeys: String, CodingKey {
        case eventID = "event_id"
        case deviceID = "device_id"
        case createdAt = "created_at"
    }
}

private struct RevokedDeviceRow: Decodable {
    let deviceID: UUID
    let revokedAt: Date
    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case revokedAt = "revoked_at"
    }
}

private struct DeviceControlVersionRow: Decodable {
    let userID: UUID
    let deviceID: UUID
    let latestChangeVersion: Int64
    let updatedAt: Date
    enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case deviceID = "device_id"
        case latestChangeVersion = "latest_change_version"
        case updatedAt = "updated_at"
    }
}
