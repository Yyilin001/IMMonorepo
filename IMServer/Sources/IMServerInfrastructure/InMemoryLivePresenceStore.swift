import Foundation
import IMCore
import IMServerContracts
import Synchronization

/// 纯内存 64 分片在线连接租约存储。
///
/// 按确定性 `UserID` FNV-1a 哈希划分为 64 个 `Mutex` 分片：
/// - 单用户操作（准入、单连接移除、可见过期时刻查询、发布抑制切换）仅锁定所属分片；
/// - 跨用户批量操作（`renewConnections`、`removePresenceBatch`）严格按 `0..<64` 升序加锁，彻底消除死锁；
/// - 心跳续租、连接移除与批量移除完全在内存完成，0 次 PostgreSQL 查询。
public final class InMemoryLivePresenceStore: Sendable {
    private static let stripeCount = 64
    private static let postgresEpoch = Date(timeIntervalSince1970: 946_684_800)

    private struct WeakStoreBox: @unchecked Sendable {
        weak var value: InMemoryLivePresenceStore?
    }

    private static let liveStores = Mutex<[ObjectIdentifier: WeakStoreBox]>([:])

    package struct LeaseSnapshot: Equatable, Sendable {
        package let connectionID: UUID
        package let userID: UserID
        package let deviceID: DeviceID
        package let expiresAtMicroseconds: Int64
        package let updatedAtMicroseconds: Int64
        package let publicationSuppressed: Bool
    }

    private struct LeaseEntry: Sendable {
        let userID: UserID
        let deviceID: DeviceID
        var expiresAtMicroseconds: Int64
        var updatedAtMicroseconds: Int64
        var publicationSuppressed: Bool

        var expiresAtDate: Date {
            if expiresAtMicroseconds == .max {
                return Date(timeIntervalSince1970: .infinity)
            }
            if expiresAtMicroseconds == .min {
                return Date(timeIntervalSince1970: -.infinity)
            }
            return Date(
                timeInterval: Double(expiresAtMicroseconds) / 1_000_000,
                since: InMemoryLivePresenceStore.postgresEpoch
            )
        }
    }

    private struct PreferenceCacheEntry: Sendable {
        let value: Bool
        let expiresAtMicroseconds: Int64
    }

    private struct UserState: Sendable {
        var connections: [UUID: LeaseEntry] = [:]
    }

    private struct StripeState: Sendable {
        var users: [UserID: UserState] = [:]
        var preferenceCache: [UserID: PreferenceCacheEntry] = [:]
        var operationCount: UInt64 = 0
    }

    private final class Stripe: Sendable {
        let mutex = Mutex(StripeState())
    }

    private final class OwnerStripe: Sendable {
        let mutex = Mutex<[UUID: UserID]>([:])
    }

    private static let amortizedSweepInterval: UInt64 = 256

    public let onlineLease: TimeInterval
    private let preferenceTTLMicroseconds: Int64
    private let maxPreferenceEntriesPerStripe: Int
    private let clock: @Sendable () -> Date
    private let stripes: [Stripe]
    private let ownerStripes: [OwnerStripe]

    public init(
        onlineLease: TimeInterval = 90,
        clock: @escaping @Sendable () -> Date = Date.init,
        preferenceTTL: TimeInterval = 30,
        maxPreferenceEntries: Int = 100_000
    ) throws {
        guard onlineLease > 0,
              let rounded = Int64(exactly: (onlineLease * 1_000_000).rounded(.up)),
              rounded > 0,
              preferenceTTL > 0,
              let roundedPreferenceTTL = Int64(exactly: (preferenceTTL * 1_000_000).rounded(.up)),
              roundedPreferenceTTL > 0
        else {
            throw LiveActivityConfigurationError.invalidOnlineLease
        }
        self.onlineLease = onlineLease
        self.preferenceTTLMicroseconds = roundedPreferenceTTL
        let boundedMaxEntries = max(1, maxPreferenceEntries)
        self.maxPreferenceEntriesPerStripe = max(1, (boundedMaxEntries + Self.stripeCount - 1) / Self.stripeCount)
        self.clock = clock
        self.stripes = (0..<Self.stripeCount).map { _ in Stripe() }
        self.ownerStripes = (0..<Self.stripeCount).map { _ in OwnerStripe() }
        let id = ObjectIdentifier(self)
        let box = WeakStoreBox(value: self)
        Self.liveStores.withLock { $0[id] = box }
    }

    deinit {
        let id = ObjectIdentifier(self)
        _ = Self.liveStores.withLock { $0.removeValue(forKey: id) }
    }

    // MARK: - 在线隐私偏好有界 TTL 内存缓存

    public func cachedOnlinePresencePreference(for userID: UserID) -> Bool? {
        guard let nowTS = try? PersistenceTimestamp(date: clock()) else { return nil }
        return stripes[Self.stripeIndex(for: userID)].mutex.withLock { state in
            Self.livePreference(for: userID, in: &state, nowMicroseconds: nowTS.microseconds)
        }
    }

    public func setOnlinePresencePreference(for userID: UserID, allowsOnlinePresence: Bool) {
        guard let nowTS = try? PersistenceTimestamp(date: clock()) else { return }
        let nowMicros = nowTS.microseconds
        let (sum, overflow) = nowMicros.addingReportingOverflow(preferenceTTLMicroseconds)
        let expiresAtMicros = overflow ? Int64.max : sum
        let perStripeCap = maxPreferenceEntriesPerStripe
        stripes[Self.stripeIndex(for: userID)].mutex.withLock { state in
            state.preferenceCache[userID] = PreferenceCacheEntry(
                value: allowsOnlinePresence,
                expiresAtMicroseconds: expiresAtMicros
            )
            if state.preferenceCache.count > perStripeCap {
                state.preferenceCache = state.preferenceCache.filter { $0.value.expiresAtMicroseconds > nowMicros }
                if state.preferenceCache.count > perStripeCap {
                    let targetCount = max(1, perStripeCap - max(1, perStripeCap / 8))
                    let evictCount = state.preferenceCache.count - targetCount
                    if evictCount > 0 {
                        let oldestKeys = state.preferenceCache
                            .sorted { $0.value.expiresAtMicroseconds < $1.value.expiresAtMicroseconds }
                            .prefix(evictCount)
                            .map(\.key)
                        for key in oldestKeys {
                            state.preferenceCache.removeValue(forKey: key)
                        }
                    }
                }
            }
        }
    }

    package static func broadcastOnlinePresencePreference(for userID: UserID, allowsOnlinePresence: Bool) {
        let targets: [InMemoryLivePresenceStore] = liveStores.withLock { stores in
            var active: [InMemoryLivePresenceStore] = []
            var dead: [ObjectIdentifier] = []
            for (id, box) in stores {
                if let instance = box.value {
                    active.append(instance)
                } else {
                    dead.append(id)
                }
            }
            for id in dead {
                stores.removeValue(forKey: id)
            }
            return active
        }
        for target in targets {
            target.setOnlinePresencePreference(for: userID, allowsOnlinePresence: allowsOnlinePresence)
        }
    }

    // MARK: - 时间边界校验

    package func validatedLeaseExpiry(now: Date) throws -> Date {
        let expiry = now.addingTimeInterval(onlineLease)
        guard postgresTimestampPrecedes(now, expiry),
              let milliseconds = try? gatewayMilliseconds(expiry),
              Double(milliseconds) > now.timeIntervalSince1970 * 1_000
        else {
            throw LiveActivityStoreError.corruptPersistenceState
        }
        return expiry
    }

    private func sampleServerWindow() throws -> (
        now: PersistenceTimestamp,
        expiry: PersistenceTimestamp,
        nowDate: Date,
        expiryDate: Date
    ) {
        let rawNow = clock()
        guard let nowTS = try? PersistenceTimestamp(date: rawNow) else {
            throw LiveActivityStoreError.corruptPersistenceState
        }
        let nowDate = nowTS.date
        let rawExpiry = try validatedLeaseExpiry(now: nowDate)
        guard let expiryTS = try? PersistenceTimestamp(date: rawExpiry),
              expiryTS.microseconds > nowTS.microseconds
        else {
            throw LiveActivityStoreError.corruptPersistenceState
        }
        return (nowTS, expiryTS, nowDate, expiryTS.date)
    }

    private static func validatedIdentity(_ identity: AuthenticatedConnection) throws {
        _ = try persistenceUUID(identity.userID, invalid: LiveActivityStoreError.corruptPersistenceState)
        _ = try persistenceUUID(identity.deviceID, invalid: LiveActivityStoreError.corruptPersistenceState)
    }

    // MARK: - 租约生命周期管理

    public func admitConnection(
        identity: AuthenticatedConnection,
        connectionID: UUID,
        publicationSuppressed: Bool,
        policy: AuthenticatedConnectionAdmissionPolicy,
        now: Date
    ) async throws -> AuthenticatedConnectionLeaseOutcome {
        try await admitConnectionRefresh(
            identity: identity,
            connectionID: connectionID,
            publicationSuppressed: publicationSuppressed,
            policy: policy,
            now: now
        ).outcome
    }

    public func admitConnectionRefresh(
        identity: AuthenticatedConnection,
        connectionID: UUID,
        publicationSuppressed: Bool,
        policy: AuthenticatedConnectionAdmissionPolicy,
        now: Date
    ) async throws -> LivePresenceLeaseRefresh {
        _ = try validatedLeaseExpiry(now: now)
        try Self.validatedIdentity(identity)

        let existingOwner = ownerForConnection(connectionID)
        var involvedUsers: [UserID] = [identity.userID]
        if let existingOwner, existingOwner != identity.userID {
            involvedUsers.append(existingOwner)
        }

        return try withLockedStripes(for: involvedUsers) { states in
            if let existingOwner, existingOwner != identity.userID {
                let ownerSlot = Self.stripeIndex(for: existingOwner)
                if states[ownerSlot]?.users[existingOwner]?.connections[connectionID] != nil {
                    throw LiveActivityStoreError.corruptPersistenceState
                }
            }

            let window = try sampleServerWindow()
            let userSlot = Self.stripeIndex(for: identity.userID)
            var userState = states[userSlot]?.users[identity.userID] ?? UserState()

            // 清理该用户其他已过期连接租约。
            var purgedIDs: [UUID] = []
            for (id, entry) in userState.connections where id != connectionID && entry.expiresAtMicroseconds <= window.now.microseconds {
                purgedIDs.append(id)
            }
            for id in purgedIDs {
                userState.connections.removeValue(forKey: id)
            }

            if let existing = userState.connections[connectionID],
               existing.userID != identity.userID || existing.deviceID != identity.deviceID
            {
                throw LiveActivityStoreError.corruptPersistenceState
            }

            for id in purgedIDs {
                releaseOwnerIfMatching(connectionID: id, expectedUserID: identity.userID)
            }

            var userCount = 0
            var deviceCount = 0
            for (id, entry) in userState.connections where id != connectionID && entry.expiresAtMicroseconds > window.now.microseconds {
                userCount += 1
                if entry.deviceID == identity.deviceID {
                    deviceCount += 1
                }
            }

            guard deviceCount < policy.maximumConnectionsPerDevice,
                  userCount < policy.maximumConnectionsPerUser
            else {
                if userState.connections.isEmpty {
                    states[userSlot]?.users.removeValue(forKey: identity.userID)
                } else {
                    states[userSlot]?.users[identity.userID] = userState
                }
                if var stripe = states[userSlot] {
                    maybeAmortizedSweep(&stripe, nowMicroseconds: window.now.microseconds)
                    states[userSlot] = stripe
                }
                return .init(outcome: .rejected, allowsOnlinePresence: false)
            }

            let updatedEntry: LeaseEntry
            if var existing = userState.connections[connectionID] {
                existing.publicationSuppressed = publicationSuppressed
                existing.expiresAtMicroseconds = max(existing.expiresAtMicroseconds, window.expiry.microseconds)
                existing.updatedAtMicroseconds = max(existing.updatedAtMicroseconds, window.now.microseconds)
                updatedEntry = existing
            } else {
                updatedEntry = LeaseEntry(
                    userID: identity.userID,
                    deviceID: identity.deviceID,
                    expiresAtMicroseconds: window.expiry.microseconds,
                    updatedAtMicroseconds: window.now.microseconds,
                    publicationSuppressed: publicationSuppressed
                )
            }
            userState.connections[connectionID] = updatedEntry
            var stripe = states[userSlot] ?? StripeState()
            stripe.users[identity.userID] = userState
            claimOwner(connectionID: connectionID, userID: identity.userID)

            let allows = Self.livePreference(for: identity.userID, in: &stripe, nowMicroseconds: window.now.microseconds) ?? true
            maybeAmortizedSweep(&stripe, nowMicroseconds: window.now.microseconds)
            states[userSlot] = stripe
            return try Self.confirmedRefresh(entry: updatedEntry, serverNow: window.now, allows: allows)
        }
    }

    public func renewConnection(
        identity: AuthenticatedConnection,
        connectionID: UUID,
        now: Date
    ) async throws -> AuthenticatedConnectionLeaseOutcome {
        _ = try validatedLeaseExpiry(now: now)
        let result = try await renewConnections([.init(identity: identity, connectionID: connectionID, now: now)])
        guard let value = result[connectionID] else {
            throw LiveActivityStoreError.corruptPersistenceState
        }
        return value.outcome
    }

    public func renewConnections(
        _ requests: [LivePresenceLeaseRenewalRequest]
    ) async throws -> [UUID: LivePresenceLeaseRefresh] {
        guard requests.count <= 256 else {
            throw LiveActivityStoreError.corruptPersistenceState
        }
        guard !requests.isEmpty else { return [:] }

        var unique: [UUID: LivePresenceLeaseRenewalRequest] = [:]
        var rejected: [UUID: LivePresenceLeaseRefresh] = [:]
        for request in requests {
            guard (try? validatedLeaseExpiry(now: request.now)) != nil else {
                rejected[request.connectionID] = .init(outcome: .rejected, allowsOnlinePresence: false)
                continue
            }
            if let old = unique[request.connectionID] {
                guard old.identity == request.identity else {
                    throw LiveActivityStoreError.corruptPersistenceState
                }
            }
            unique[request.connectionID] = request
        }
        guard !unique.isEmpty else { return rejected }

        let ordered = unique.values.sorted { $0.connectionID.uuidString < $1.connectionID.uuidString }
        for request in ordered {
            try Self.validatedIdentity(request.identity)
        }

        let refreshed: [UUID: LivePresenceLeaseRefresh] = try withLockedStripes(
            for: ordered.map(\.identity.userID)
        ) { states in
            let window = try sampleServerWindow()
            var result: [UUID: LivePresenceLeaseRefresh] = [:]
            result.reserveCapacity(ordered.count)
            var touchedSlots: Set<Int> = []
            for request in ordered {
                let slot = Self.stripeIndex(for: request.identity.userID)
                touchedSlots.insert(slot)
                var stripe = states[slot] ?? StripeState()
                let allows = Self.livePreference(for: request.identity.userID, in: &stripe, nowMicroseconds: window.now.microseconds) ?? true
                if var userState = stripe.users[request.identity.userID] {
                    if var lease = userState.connections[request.connectionID],
                       lease.userID == request.identity.userID,
                       lease.deviceID == request.identity.deviceID,
                       lease.expiresAtMicroseconds > window.now.microseconds
                    {
                        lease.expiresAtMicroseconds = max(lease.expiresAtMicroseconds, window.expiry.microseconds)
                        lease.updatedAtMicroseconds = max(lease.updatedAtMicroseconds, window.now.microseconds)
                        userState.connections[request.connectionID] = lease
                        stripe.users[request.identity.userID] = userState
                        states[slot] = stripe
                        result[request.connectionID] = try Self.confirmedRefresh(
                            entry: lease,
                            serverNow: window.now,
                            allows: allows
                        )
                    } else {
                        // 主动清理已过期租约（包括本次请求命中的过期连接与该用户其他已过期连接）。
                        var purgedIDs: [UUID] = []
                        for (id, entry) in userState.connections where entry.expiresAtMicroseconds <= window.now.microseconds {
                            purgedIDs.append(id)
                        }
                        for id in purgedIDs {
                            userState.connections.removeValue(forKey: id)
                            releaseOwnerIfMatching(connectionID: id, expectedUserID: request.identity.userID)
                        }
                        if userState.connections.isEmpty {
                            stripe.users.removeValue(forKey: request.identity.userID)
                        } else {
                            stripe.users[request.identity.userID] = userState
                        }
                        states[slot] = stripe
                        result[request.connectionID] = .init(outcome: .rejected, allowsOnlinePresence: allows)
                    }
                } else {
                    states[slot] = stripe
                    result[request.connectionID] = .init(outcome: .rejected, allowsOnlinePresence: allows)
                }
            }
            for slot in touchedSlots {
                if var stripe = states[slot] {
                    maybeAmortizedSweep(&stripe, nowMicroseconds: window.now.microseconds)
                    states[slot] = stripe
                }
            }
            return result
        }

        return rejected.merging(refreshed) { _, actual in actual }
    }

    public func setPresencePublication(
        identity: AuthenticatedConnection,
        connectionID: UUID,
        suppressed: Bool,
        now: Date
    ) async throws -> PresencePublicationLeaseObservation {
        guard let nowTS = try? PersistenceTimestamp(date: now) else {
            throw LiveActivityStoreError.corruptPersistenceState
        }
        try Self.validatedIdentity(identity)

        let slot = Self.stripeIndex(for: identity.userID)
        return try stripes[slot].mutex.withLock { state in
            guard var userState = state.users[identity.userID],
                  var lease = userState.connections[connectionID],
                  lease.userID == identity.userID,
                  lease.deviceID == identity.deviceID,
                  lease.expiresAtMicroseconds > nowTS.microseconds
            else {
                _ = purgeExpiredConnections(for: identity.userID, in: &state, nowMicroseconds: nowTS.microseconds)
                throw LiveActivityStoreError.corruptPersistenceState
            }
            lease.publicationSuppressed = suppressed
            userState.connections[connectionID] = lease
            state.users[identity.userID] = userState

            let allowed = Self.livePreference(for: identity.userID, in: &state, nowMicroseconds: nowTS.microseconds) ?? true
            let expiry = Self.computeLatestVisibleExpiry(in: userState, nowMicroseconds: nowTS.microseconds)
            if allowed, let expiry {
                guard postgresTimestampCanEncode(expiry) else {
                    throw LiveActivityStoreError.corruptPersistenceState
                }
                return .init(isOnline: true, expiresAt: expiry)
            }
            return .init(isOnline: false, expiresAt: now)
        }
    }

    public func removePresence(
        identity: AuthenticatedConnection,
        connectionID: UUID,
        now: Date
    ) async throws -> Bool {
        guard let nowTS = try? PersistenceTimestamp(date: now) else {
            throw LiveActivityStoreError.corruptPersistenceState
        }
        try Self.validatedIdentity(identity)

        let slot = Self.stripeIndex(for: identity.userID)
        return stripes[slot].mutex.withLock { state in
            guard var userState = state.users[identity.userID] else { return false }
            if let existing = userState.connections[connectionID],
               existing.userID == identity.userID,
               existing.deviceID == identity.deviceID
            {
                userState.connections.removeValue(forKey: connectionID)
                releaseOwnerIfMatching(connectionID: connectionID, expectedUserID: identity.userID)
            }
            var expiredIDs: [UUID] = []
            for (id, entry) in userState.connections where entry.expiresAtMicroseconds <= nowTS.microseconds {
                expiredIDs.append(id)
            }
            for id in expiredIDs {
                userState.connections.removeValue(forKey: id)
                releaseOwnerIfMatching(connectionID: id, expectedUserID: identity.userID)
            }
            let stillOnline = userState.connections.values.contains {
                !$0.publicationSuppressed && $0.expiresAtMicroseconds > nowTS.microseconds
            }
            if userState.connections.isEmpty {
                state.users.removeValue(forKey: identity.userID)
            } else {
                state.users[identity.userID] = userState
            }
            maybeAmortizedSweep(&state, nowMicroseconds: nowTS.microseconds)
            return stillOnline
        }
    }

    public func removePresenceBatch(
        _ requests: [LivePresenceLeaseRemovalRequest],
        now: Date
    ) async throws -> [UUID: Bool] {
        guard requests.count <= 256,
              let nowTS = try? PersistenceTimestamp(date: now)
        else {
            throw LiveActivityStoreError.corruptPersistenceState
        }
        guard let first = requests.first else { return [:] }
        if requests.count == 1 {
            let online = try await removePresence(identity: first.identity, connectionID: first.connectionID, now: now)
            return [first.connectionID: online]
        }
        let ids = requests.map(\.connectionID)
        guard Set(ids).count == ids.count else {
            throw LiveActivityStoreError.corruptPersistenceState
        }
        for request in requests {
            try Self.validatedIdentity(request.identity)
        }

        return withLockedStripes(for: requests.map(\.identity.userID)) { states in
            var touchedSlots: Set<Int> = []
            for request in requests {
                let slot = Self.stripeIndex(for: request.identity.userID)
                touchedSlots.insert(slot)
                guard var userState = states[slot]?.users[request.identity.userID] else { continue }
                if let existing = userState.connections[request.connectionID],
                   existing.userID == request.identity.userID,
                   existing.deviceID == request.identity.deviceID
                {
                    userState.connections.removeValue(forKey: request.connectionID)
                    releaseOwnerIfMatching(connectionID: request.connectionID, expectedUserID: request.identity.userID)
                }
                var expiredIDs: [UUID] = []
                for (id, entry) in userState.connections where entry.expiresAtMicroseconds <= nowTS.microseconds {
                    expiredIDs.append(id)
                }
                for id in expiredIDs {
                    userState.connections.removeValue(forKey: id)
                    releaseOwnerIfMatching(connectionID: id, expectedUserID: request.identity.userID)
                }
                if userState.connections.isEmpty {
                    states[slot]?.users.removeValue(forKey: request.identity.userID)
                } else {
                    states[slot]?.users[request.identity.userID] = userState
                }
            }
            for slot in touchedSlots {
                if var stripe = states[slot] {
                    maybeAmortizedSweep(&stripe, nowMicroseconds: nowTS.microseconds)
                    states[slot] = stripe
                }
            }

            var onlineByUser: [UserID: Bool] = [:]
            var result: [UUID: Bool] = [:]
            result.reserveCapacity(requests.count)
            for request in requests {
                let userID = request.identity.userID
                let isOnline: Bool
                if let cached = onlineByUser[userID] {
                    isOnline = cached
                } else {
                    let slot = Self.stripeIndex(for: userID)
                    let computed = states[slot]?.users[userID]?.connections.values.contains {
                        !$0.publicationSuppressed && $0.expiresAtMicroseconds > nowTS.microseconds
                    } ?? false
                    onlineByUser[userID] = computed
                    isOnline = computed
                }
                result[request.connectionID] = isOnline
            }
            return result
        }
    }

    public func allowsOnlinePresence(userID: UserID) async throws -> Bool {
        _ = try persistenceUUID(userID, invalid: LiveActivityStoreError.corruptPersistenceState)
        return cachedOnlinePresencePreference(for: userID) ?? true
    }

    /// 读取目标用户在 `now` 时刻的最大未抑制活跃租约到期时间，并惰性清理该用户的已过期连接。
    public func latestVisibleExpiry(for userID: UserID, now: Date) -> Date? {
        guard let nowTS = try? PersistenceTimestamp(date: now) else { return nil }
        let slot = Self.stripeIndex(for: userID)
        return stripes[slot].mutex.withLock { state in
            _ = purgeExpiredConnections(for: userID, in: &state, nowMicroseconds: nowTS.microseconds)
            guard let userState = state.users[userID] else { return nil }
            return Self.computeLatestVisibleExpiry(in: userState, nowMicroseconds: nowTS.microseconds)
        }
    }

    /// 主动清扫全部分片中已过期的连接租约与隐私偏好缓存条目，返回被清理的过期租约总数。
    @discardableResult
    public func sweepExpired(now: Date? = nil) -> Int {
        guard let nowTS = try? PersistenceTimestamp(date: now ?? clock()) else { return 0 }
        var removed = 0
        for stripe in stripes {
            removed += stripe.mutex.withLock { state in
                sweepStripe(&state, nowMicroseconds: nowTS.microseconds)
            }
        }
        return removed
    }

    // MARK: - 测试辅助接口（package 级，不对外暴露）

    package func seedLeaseForTesting(
        connectionID: UUID,
        userID: UserID,
        deviceID: DeviceID,
        expiresAt: Date,
        updatedAt: Date,
        publicationSuppressed: Bool = false
    ) throws {
        let expiresMicros = try Self.testingMicroseconds(for: expiresAt)
        let updatedMicros = try Self.testingMicroseconds(for: updatedAt)
        seedLeaseMicrosecondsForTesting(
            connectionID: connectionID,
            userID: userID,
            deviceID: deviceID,
            expiresAtMicroseconds: expiresMicros,
            updatedAtMicroseconds: updatedMicros,
            publicationSuppressed: publicationSuppressed
        )
    }

    package func seedLeaseMicrosecondsForTesting(
        connectionID: UUID,
        userID: UserID,
        deviceID: DeviceID,
        expiresAtMicroseconds: Int64,
        updatedAtMicroseconds: Int64,
        publicationSuppressed: Bool = false
    ) {
        let slot = Self.stripeIndex(for: userID)
        stripes[slot].mutex.withLock { state in
            var userState = state.users[userID] ?? UserState()
            userState.connections[connectionID] = LeaseEntry(
                userID: userID,
                deviceID: deviceID,
                expiresAtMicroseconds: expiresAtMicroseconds,
                updatedAtMicroseconds: updatedAtMicroseconds,
                publicationSuppressed: publicationSuppressed
            )
            state.users[userID] = userState
            claimOwner(connectionID: connectionID, userID: userID)
        }
    }

    package func updateLeaseExpiryMicrosecondsForTesting(
        connectionID: UUID,
        expiresAtMicroseconds: Int64
    ) {
        guard let owner = ownerForConnection(connectionID) else { return }
        let slot = Self.stripeIndex(for: owner)
        stripes[slot].mutex.withLock { state in
            state.users[owner]?.connections[connectionID]?.expiresAtMicroseconds = expiresAtMicroseconds
        }
    }

    package func updateUserLeasesExpiryForTesting(
        userID: UserID,
        expiresAt: Date
    ) throws {
        let micros = try Self.testingMicroseconds(for: expiresAt)
        let slot = Self.stripeIndex(for: userID)
        stripes[slot].mutex.withLock { state in
            guard var userState = state.users[userID] else { return }
            for key in userState.connections.keys {
                userState.connections[key]?.expiresAtMicroseconds = micros
            }
            state.users[userID] = userState
        }
    }

    package func deleteLeaseForTesting(connectionID: UUID) {
        guard let owner = ownerForConnection(connectionID) else { return }
        let slot = Self.stripeIndex(for: owner)
        stripes[slot].mutex.withLock { state in
            guard var userState = state.users[owner] else { return }
            userState.connections.removeValue(forKey: connectionID)
            releaseOwnerIfMatching(connectionID: connectionID, expectedUserID: owner)
            if userState.connections.isEmpty {
                state.users.removeValue(forKey: owner)
            } else {
                state.users[owner] = userState
            }
        }
    }

    package func clearAllLeasesForTesting() {
        withLockedStripeIndices(Array(0..<Self.stripeCount)) { states in
            for idx in 0..<Self.stripeCount {
                states[idx]?.users.removeAll()
            }
        }
        for ownerStripe in ownerStripes {
            ownerStripe.mutex.withLock { $0.removeAll() }
        }
    }

    package var trackedUserCountForTesting: Int {
        stripes.reduce(into: 0) { count, stripe in
            count += stripe.mutex.withLock { $0.users.count }
        }
    }

    package var trackedOwnerCountForTesting: Int {
        ownerStripes.reduce(into: 0) { count, stripe in
            count += stripe.mutex.withLock { $0.count }
        }
    }

    package var cachedPreferenceCountForTesting: Int {
        stripes.reduce(into: 0) { count, stripe in
            count += stripe.mutex.withLock { $0.preferenceCache.count }
        }
    }

    package func leaseSnapshotsForTesting(userID: UserID? = nil) -> [LeaseSnapshot] {
        if let userID {
            let slot = Self.stripeIndex(for: userID)
            return stripes[slot].mutex.withLock { state in
                guard let userState = state.users[userID] else { return [] }
                return userState.connections.map { id, entry in
                    LeaseSnapshot(
                        connectionID: id,
                        userID: entry.userID,
                        deviceID: entry.deviceID,
                        expiresAtMicroseconds: entry.expiresAtMicroseconds,
                        updatedAtMicroseconds: entry.updatedAtMicroseconds,
                        publicationSuppressed: entry.publicationSuppressed
                    )
                }.sorted { $0.connectionID.uuidString < $1.connectionID.uuidString }
            }
        }
        return withLockedStripeIndices(Array(0..<Self.stripeCount)) { states in
            var all: [LeaseSnapshot] = []
            for idx in 0..<Self.stripeCount {
                guard let stripe = states[idx] else { continue }
                for userState in stripe.users.values {
                    for (id, entry) in userState.connections {
                        all.append(
                            LeaseSnapshot(
                                connectionID: id,
                                userID: entry.userID,
                                deviceID: entry.deviceID,
                                expiresAtMicroseconds: entry.expiresAtMicroseconds,
                                updatedAtMicroseconds: entry.updatedAtMicroseconds,
                                publicationSuppressed: entry.publicationSuppressed
                            )
                        )
                    }
                }
            }
            return all.sorted { $0.connectionID.uuidString < $1.connectionID.uuidString }
        }
    }

    private static func testingMicroseconds(for date: Date) throws -> Int64 {
        let seconds = date.timeIntervalSince1970
        if seconds == .infinity { return .max }
        if seconds == -.infinity { return .min }
        guard let ts = try? PersistenceTimestamp(date: date) else {
            throw LiveActivityStoreError.corruptPersistenceState
        }
        return ts.microseconds
    }

    // MARK: - 内部工具与升序多路加锁

    private static func livePreference(
        for userID: UserID,
        in state: inout StripeState,
        nowMicroseconds: Int64
    ) -> Bool? {
        guard let entry = state.preferenceCache[userID] else { return nil }
        if entry.expiresAtMicroseconds > nowMicroseconds {
            return entry.value
        }
        state.preferenceCache.removeValue(forKey: userID)
        return nil
    }

    @discardableResult
    private func purgeExpiredConnections(
        for userID: UserID,
        in state: inout StripeState,
        nowMicroseconds: Int64
    ) -> Int {
        guard var userState = state.users[userID] else { return 0 }
        var expiredIDs: [UUID] = []
        for (id, entry) in userState.connections where entry.expiresAtMicroseconds <= nowMicroseconds {
            expiredIDs.append(id)
        }
        guard !expiredIDs.isEmpty else { return 0 }
        for id in expiredIDs {
            userState.connections.removeValue(forKey: id)
            releaseOwnerIfMatching(connectionID: id, expectedUserID: userID)
        }
        if userState.connections.isEmpty {
            state.users.removeValue(forKey: userID)
        } else {
            state.users[userID] = userState
        }
        return expiredIDs.count
    }

    private func sweepStripe(_ state: inout StripeState, nowMicroseconds: Int64) -> Int {
        var removed = 0
        var emptyUsers: [UserID] = []
        for userID in Array(state.users.keys) {
            guard var userState = state.users[userID] else { continue }
            var expiredIDs: [UUID] = []
            for (id, entry) in userState.connections where entry.expiresAtMicroseconds <= nowMicroseconds {
                expiredIDs.append(id)
            }
            if !expiredIDs.isEmpty {
                for id in expiredIDs {
                    userState.connections.removeValue(forKey: id)
                    releaseOwnerIfMatching(connectionID: id, expectedUserID: userID)
                }
                removed += expiredIDs.count
                if userState.connections.isEmpty {
                    emptyUsers.append(userID)
                } else {
                    state.users[userID] = userState
                }
            } else if userState.connections.isEmpty {
                emptyUsers.append(userID)
            }
        }
        for userID in emptyUsers {
            state.users.removeValue(forKey: userID)
        }
        if !state.preferenceCache.isEmpty {
            state.preferenceCache = state.preferenceCache.filter { $0.value.expiresAtMicroseconds > nowMicroseconds }
        }
        return removed
    }

    private func maybeAmortizedSweep(_ state: inout StripeState, nowMicroseconds: Int64) {
        state.operationCount &+= 1
        if state.operationCount.isMultiple(of: Self.amortizedSweepInterval) {
            _ = sweepStripe(&state, nowMicroseconds: nowMicroseconds)
        }
    }

    private static func computeLatestVisibleExpiry(in userState: UserState, nowMicroseconds: Int64) -> Date? {
        var maxEntry: LeaseEntry?
        for entry in userState.connections.values where !entry.publicationSuppressed && entry.expiresAtMicroseconds > nowMicroseconds {
            if let current = maxEntry {
                if entry.expiresAtMicroseconds > current.expiresAtMicroseconds {
                    maxEntry = entry
                }
            } else {
                maxEntry = entry
            }
        }
        return maxEntry?.expiresAtDate
    }

    private static func confirmedRefresh(
        entry: LeaseEntry,
        serverNow: PersistenceTimestamp,
        allows: Bool
    ) throws -> LivePresenceLeaseRefresh {
        let expiry = entry.expiresAtDate
        let remaining = (Double(entry.expiresAtMicroseconds) - Double(serverNow.microseconds)) / 1_000_000.0
        guard postgresTimestampMicrosecondsCanEncode(entry.expiresAtMicroseconds),
              postgresTimestampCanEncode(expiry),
              remaining.isFinite,
              remaining > 0
        else {
            throw LiveActivityStoreError.corruptPersistenceState
        }
        return .init(
            outcome: .accepted(expiresAt: expiry),
            allowsOnlinePresence: allows,
            remainingLeaseSeconds: remaining
        )
    }

    private func ownerForConnection(_ connectionID: UUID) -> UserID? {
        ownerStripes[Self.ownerStripeIndex(for: connectionID)].mutex.withLock { $0[connectionID] }
    }

    private func claimOwner(connectionID: UUID, userID: UserID) {
        ownerStripes[Self.ownerStripeIndex(for: connectionID)].mutex.withLock { $0[connectionID] = userID }
    }

    private func releaseOwnerIfMatching(connectionID: UUID, expectedUserID: UserID) {
        ownerStripes[Self.ownerStripeIndex(for: connectionID)].mutex.withLock { owners in
            if owners[connectionID] == expectedUserID {
                owners.removeValue(forKey: connectionID)
            }
        }
    }

    private func withLockedStripes<R: Sendable, E: Error>(
        for userIDs: some Sequence<UserID>,
        _ body: (inout [Int: StripeState]) throws(E) -> R
    ) throws(E) -> R {
        let indices = Array(Set(userIDs.map(Self.stripeIndex))).sorted()
        return try withLockedStripeIndices(indices, body)
    }

    private func withLockedStripeIndices<R: Sendable, E: Error>(
        _ sortedIndices: [Int],
        _ body: (inout [Int: StripeState]) throws(E) -> R
    ) throws(E) -> R {
        let (result, _) = try lockStripeStep(
            sortedIndices: sortedIndices,
            position: 0,
            collected: [:],
            body: body
        )
        return result
    }

    private func lockStripeStep<R: Sendable, E: Error>(
        sortedIndices: [Int],
        position: Int,
        collected: [Int: StripeState],
        body: (inout [Int: StripeState]) throws(E) -> R
    ) throws(E) -> (R, [Int: StripeState]) {
        if position == sortedIndices.count {
            var mutable = collected
            let result = try body(&mutable)
            return (result, mutable)
        }
        let stripeIdx = sortedIndices[position]
        return try stripes[stripeIdx].mutex.withLock { stripeState throws(E) -> (R, [Int: StripeState]) in
            var nextCollected = collected
            nextCollected[stripeIdx] = stripeState
            let (result, updated) = try self.lockStripeStep(
                sortedIndices: sortedIndices,
                position: position + 1,
                collected: nextCollected,
                body: body
            )
            if let newState = updated[stripeIdx] {
                stripeState = newState
            }
            return (result, updated)
        }
    }

    private static func stripeIndex(for userID: UserID) -> Int {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in userID.rawValue.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return Int(hash & 63)
    }

    private static func ownerStripeIndex(for connectionID: UUID) -> Int {
        var hash: UInt64 = 0xcbf29ce484222325
        withUnsafeBytes(of: connectionID.uuid) { bytes in
            for byte in bytes {
                hash ^= UInt64(byte)
                hash &*= 0x100000001b3
            }
        }
        return Int(hash & 63)
    }
}
