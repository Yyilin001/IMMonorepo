import Foundation
import IMActorContracts
import IMServerInfrastructure
import Logging
import NIOCore
import PostgresKit
import PostgresNIO
import Synchronization
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Coordinates per-shard single-active Room Core writer authority using a dedicated PostgreSQL
/// session advisory lock paired with a bounded TTL lease and backend-session settlement.
///
/// - Steady state: a background renewal loop refreshes `im.room_core_writer.lease_expires_at`
///   for `roomShardID` and extends local `ActorServiceQualification` monotonically.
/// - Transient control-session drop: if the control TCP session drops while the local lease
///   remains valid, the renewal loop automatically reconnects, re-acquires the shard's advisory
///   lock, verifies its `(room_shard_id, epoch, incarnation)` ownership, and resumes without
///   dropping active rooms.
/// - Crash or hung writer failover: a successor waits only until `lease_expires_at` elapses
///   in PostgreSQL for `roomShardID`, terminates and settles all remaining `pg_stat_activity`
///   sessions belonging to the previous incarnation (including any half-open socket holding
///   the shard's advisory lock), increments `epoch`, and takes over automatically.
final class GatewaySingleRoomCoreAuthority: Sendable {
    enum StartupError: Error, Equatable, Sendable {
        case invalidLeasePolicy
        case preparedTransactionsUnsupported
        case writerAlreadyRunning
        case takeoverTimedOut
        case invalidEpoch
        case writerLost
    }

    struct LeasePolicy: Sendable, Equatable {
        let leaseDuration: Duration
        let renewalInterval: Duration
        let safetyMargin: Duration
        let takeoverTimeout: Duration

        static let `default` = LeasePolicy(
            leaseDuration: .seconds(15),
            renewalInterval: .seconds(5),
            safetyMargin: .seconds(3),
            takeoverTimeout: .seconds(30)
        )

        init(
            leaseDuration: Duration = .seconds(15),
            renewalInterval: Duration = .seconds(5),
            safetyMargin: Duration = .seconds(3),
            takeoverTimeout: Duration = .seconds(30)
        ) {
            self.leaseDuration = leaseDuration
            self.renewalInterval = renewalInterval
            self.safetyMargin = safetyMargin
            self.takeoverTimeout = takeoverTimeout
        }

        var leaseMilliseconds: Int64 {
            Self.milliseconds(leaseDuration)
        }

        var localValidityWindow: Duration {
            leaseDuration - safetyMargin
        }

        func validate() throws {
            let leaseMs = Self.milliseconds(leaseDuration)
            let renewMs = Self.milliseconds(renewalInterval)
            let marginMs = Self.milliseconds(safetyMargin)
            let takeoverMs = Self.milliseconds(takeoverTimeout)
            guard leaseMs >= 500,
                  leaseMs <= 300_000,
                  marginMs >= 100,
                  marginMs < leaseMs,
                  renewMs >= 50,
                  renewMs < (leaseMs - marginMs),
                  takeoverMs >= leaseMs
            else {
                throw StartupError.invalidLeasePolicy
            }
        }

        static func milliseconds(_ duration: Duration) -> Int64 {
            let (seconds, attoseconds) = duration.components
            let secPart = seconds.multipliedReportingOverflow(by: 1_000)
            if secPart.overflow { return seconds > 0 ? Int64.max : Int64.min }
            let msPart = attoseconds / 1_000_000_000_000_000
            let sum = secPart.partialValue.addingReportingOverflow(msPart)
            return sum.overflow ? Int64.max : sum.partialValue
        }
    }

    static let advisoryLockClassID: Int32 = 1_229_805_106

    static func advisoryLockObjectID(for roomShardID: String) -> Int32 {
        FixedShardSources.roomCoreWriterAdvisoryLockObjectID(for: roomShardID)
    }

    let roomShardID: String
    let epoch: UInt64
    private let lockObjectID: Int32
    private let identity: ActorHostIdentity
    private let connectionFactory: @Sendable () async throws -> PostgresConnection
    private let leasePolicy: LeasePolicy
    private let qualification: ActorServiceQualification
    private let logger: Logger
    private let onAuthorityLost: @Sendable () -> Void

    private struct CachedBackendIdentity: Sendable {
        let connectionID: ObjectIdentifier
        let pid: Int32
        let backendStart: String
    }

    private struct RuntimeState {
        var connection: PostgresConnection?
        var backendPID: Int32
        var cachedBackend: CachedBackendIdentity?
        var localValidUntil: ContinuousClock.Instant
        var closing = false
        var released = false
        var authorityLost = false
    }

    private let state: Mutex<RuntimeState>
    private let wakeSignal = RenewalWakeSignal()
    private let tasks = Mutex<(renewal: Task<Void, Never>?, watchdog: Task<Void, Never>?)>((nil, nil))

    private init(
        roomShardID: String,
        lockObjectID: Int32,
        epoch: UInt64,
        identity: ActorHostIdentity,
        initialConnection: PostgresConnection,
        initialBackendPID: Int32,
        initialBackendStart: String,
        initialLocalValidUntil: ContinuousClock.Instant,
        connectionFactory: @escaping @Sendable () async throws -> PostgresConnection,
        leasePolicy: LeasePolicy,
        qualification: ActorServiceQualification,
        logger: Logger,
        onAuthorityLost: @escaping @Sendable () -> Void
    ) {
        self.roomShardID = roomShardID
        self.lockObjectID = lockObjectID
        self.epoch = epoch
        self.identity = identity
        self.connectionFactory = connectionFactory
        self.leasePolicy = leasePolicy
        self.qualification = qualification
        self.logger = logger
        self.onAuthorityLost = onAuthorityLost
        self.state = Mutex(RuntimeState(
            connection: initialConnection,
            backendPID: initialBackendPID,
            cachedBackend: CachedBackendIdentity(
                connectionID: ObjectIdentifier(initialConnection),
                pid: initialBackendPID,
                backendStart: initialBackendStart
            ),
            localValidUntil: initialLocalValidUntil
        ))
        attachCloseObserver(to: initialConnection)
        startBackgroundLoops()
    }

    var currentControlBackendPID: Int32? {
        state.withLock { $0.connection == nil ? nil : $0.backendPID }
    }

    static func acquire(
        url: String,
        roomShardID: String,
        identity: ActorHostIdentity,
        eventLoop: any EventLoop,
        policy: PostgresRuntimePolicy,
        unixSocketPath: String? = nil,
        leasePolicy: LeasePolicy = .default,
        qualification: ActorServiceQualification,
        logger: Logger,
        onAuthorityLost: @escaping @Sendable () -> Void = { exit(EXIT_FAILURE) }
    ) async throws -> GatewaySingleRoomCoreAuthority {
        guard !roomShardID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              roomShardID.utf8.count <= 128,
              !roomShardID.utf8.contains(0),
              !identity.hostID.rawValue.isEmpty,
              identity.hostID.rawValue.utf8.count <= 128
        else {
            throw StartupError.invalidLeasePolicy
        }
        try leasePolicy.validate()
        let lockObjectID = Self.advisoryLockObjectID(for: roomShardID)
        let applicationName = ActorPostgresSessionIdentity.applicationName(identity)
        let connectionConfiguration = try makeConnectionConfiguration(
            url: url,
            policy: policy,
            unixSocketPath: unixSocketPath,
            applicationName: applicationName
        )
        let connectionIDCounter = Atomic<Int>(0)
        let makeConnection: @Sendable () async throws -> PostgresConnection = {
            let nextID = connectionIDCounter.wrappingAdd(1, ordering: .relaxed).oldValue
            let connection = try await PostgresConnection.connect(
                on: eventLoop,
                configuration: connectionConfiguration,
                id: nextID,
                logger: logger
            )
            do {
                _ = try await connection.query("SET synchronous_commit = on", logger: logger).collect()
                return connection
            } catch {
                try? await connection.close()
                throw error
            }
        }

        let takeoverDeadline = ContinuousClock.now + leasePolicy.takeoverTimeout
        let connection = try await makeConnection()
        do {
            try await verifyPreparedTransactionsDisabled(on: connection, expectedApplicationName: applicationName, logger: logger)
            try await seedWriterRowIfNeeded(on: connection, roomShardID: roomShardID, logger: logger)
            try await acquireAdvisoryLockWithExpiredTakeover(
                on: connection,
                roomShardID: roomShardID,
                lockObjectID: lockObjectID,
                identity: identity,
                deadline: takeoverDeadline,
                logger: logger
            )

            // We now exclusively hold session advisory lock (advisoryLockClassID, lockObjectID).
            // If a previous incarnation crashed without releasing its shard row, wait out any
            // remaining database TTL (guaranteeing its local qualification has already
            // revoked) and terminate any lingering pooled backends of that incarnation.
            while true {
                let row = try await readWriterRow(on: connection, roomShardID: roomShardID, logger: logger)
                guard let previousIncarnation = row.incarnation else { break }
                if previousIncarnation == identity.incarnationID || row.leaseExpired {
                    if previousIncarnation != identity.incarnationID {
                        try await settleIncarnationBackends(
                            incarnation: previousIncarnation,
                            on: connection,
                            deadline: takeoverDeadline,
                            logger: logger
                        )
                    }
                    break
                }
                guard ContinuousClock.now < takeoverDeadline else {
                    throw StartupError.takeoverTimedOut
                }
                let sleepMs = max(25, min(row.remainingMilliseconds, 250))
                try await Task.sleep(for: .milliseconds(sleepMs))
            }

            let backend = try await readCurrentBackendIdentity(on: connection, logger: logger)
            let claimStarted = ContinuousClock.now
            let leaseMs = leasePolicy.leaseMilliseconds
            _ = try await connection.query("BEGIN", logger: logger).collect()
            let epochs: [Int64]
            do {
                epochs = try await connection.query("""
                    UPDATE im.room_core_writer
                    SET epoch = epoch + 1,
                        host_id = \(identity.hostID.rawValue),
                        incarnation = \(identity.incarnationID),
                        backend_pid = \(backend.pid),
                        backend_start = \(backend.backendStart),
                        lease_expires_at = clock_timestamp() + (\(leaseMs)::bigint * INTERVAL '1 millisecond'),
                        updated_at = clock_timestamp()
                    WHERE room_shard_id = \(roomShardID)
                      AND (incarnation IS NULL
                           OR incarnation = \(identity.incarnationID)
                           OR lease_expires_at <= clock_timestamp())
                    RETURNING epoch
                    """, logger: logger).collect().map { try $0.decode(Int64.self) }
                guard let value = epochs.first else {
                    _ = try? await connection.query("ROLLBACK", logger: logger).collect()
                    throw StartupError.writerAlreadyRunning
                }
                guard let validEpoch = UInt64(exactly: value),
                      validEpoch > 0,
                      validEpoch <= RoomActorPlacementGrant.maximumEpoch
                else {
                    _ = try? await connection.query("ROLLBACK", logger: logger).collect()
                    throw StartupError.invalidEpoch
                }
                _ = try await connection.query("COMMIT", logger: logger).collect()

                let localDeadline = claimStarted + leasePolicy.localValidityWindow
                guard qualification.bindLease(validUntil: localDeadline) else {
                    throw StartupError.writerLost
                }

                logger.notice("Acquired Room Core shard writer authority", metadata: [
                    "room_shard_id": .string(roomShardID),
                    "epoch": .stringConvertible(validEpoch),
                    "incarnation": .string(identity.incarnationID.uuidString),
                    "lease_ms": .stringConvertible(leaseMs),
                ])
                return .init(
                    roomShardID: roomShardID,
                    lockObjectID: lockObjectID,
                    epoch: validEpoch,
                    identity: identity,
                    initialConnection: connection,
                    initialBackendPID: backend.pid,
                    initialBackendStart: backend.backendStart,
                    initialLocalValidUntil: localDeadline,
                    connectionFactory: makeConnection,
                    leasePolicy: leasePolicy,
                    qualification: qualification,
                    logger: logger,
                    onAuthorityLost: onAuthorityLost
                )
            } catch {
                _ = try? await connection.query("ROLLBACK", logger: logger).collect()
                throw error
            }
        } catch {
            try? await connection.close()
            throw error
        }
    }

    /// Called only after listeners, workers, room turns and database loans have drained.
    func release() async throws {
        let transition = state.withLock { state -> (alreadyReleased: Bool, lost: Bool, existingConnection: PostgresConnection?) in
            if state.released {
                return (true, state.authorityLost, nil)
            }
            state.closing = true
            state.released = true
            let conn = state.connection
            state.connection = nil
            state.cachedBackend = nil
            return (false, state.authorityLost, conn)
        }
        if transition.alreadyReleased {
            if transition.lost { throw StartupError.writerLost }
            return
        }

        let runningTasks = tasks.withLock { current -> (Task<Void, Never>?, Task<Void, Never>?) in
            let copy = current
            current = (nil, nil)
            return copy
        }
        runningTasks.0?.cancel()
        runningTasks.1?.cancel()
        wakeSignal.signal()
        await runningTasks.0?.value
        await runningTasks.1?.value

        // Pick up any connection opened by the renewal loop right before cancellation, if any.
        let orphan = state.withLock { state -> PostgresConnection? in
            let conn = state.connection
            state.connection = nil
            state.cachedBackend = nil
            return conn
        }
        var connection = orphan ?? transition.existingConnection
        if transition.existingConnection != nil, orphan != nil, orphan !== transition.existingConnection {
            try? await transition.existingConnection?.close()
        }

        if transition.lost {
            if let connection { try? await connection.close() }
            throw StartupError.writerLost
        }

        do {
            if connection == nil || connection?.isClosed == true {
                if let closed = connection { try? await closed.close() }
                connection = try await connectionFactory()
            }
            guard let activeConnection = connection else { throw StartupError.writerLost }
            _ = try await activeConnection.query("BEGIN", logger: logger).collect()
            let epochs = try await activeConnection.query("""
                UPDATE im.room_core_writer
                SET host_id = NULL,
                    incarnation = NULL,
                    backend_pid = NULL,
                    backend_start = NULL,
                    lease_expires_at = NULL,
                    updated_at = clock_timestamp()
                WHERE room_shard_id = \(roomShardID)
                  AND epoch = \(Int64(epoch))
                  AND incarnation = \(identity.incarnationID)
                RETURNING epoch
                """, logger: logger).collect().map { try $0.decode(Int64.self) }
            guard epochs == [Int64(epoch)] else {
                _ = try? await activeConnection.query("ROLLBACK", logger: logger).collect()
                try? await activeConnection.close()
                throw StartupError.writerLost
            }
            _ = try await activeConnection.query("COMMIT", logger: logger).collect()
            try await activeConnection.close()
        } catch {
            if let connection { try? await connection.close() }
            throw error
        }
    }

    // MARK: - Background Lease Renewal, Self-Healing Reconnect & Local Watchdog

    private func attachCloseObserver(to connection: PostgresConnection) {
        connection.closeFuture.whenComplete { [weak self] _ in
            guard let self else { return }
            let shouldWake = self.state.withLock { state -> Bool in
                guard !state.closing, !state.authorityLost else { return false }
                if state.connection === connection {
                    state.connection = nil
                    state.cachedBackend = nil
                }
                return true
            }
            if shouldWake {
                self.logger.warning("Room Core writer control session closed; scheduling immediate lease reconnect", metadata: [
                    "room_shard_id": .string(self.roomShardID),
                    "epoch": .stringConvertible(self.epoch),
                    "incarnation": .string(self.identity.incarnationID.uuidString),
                ])
                self.wakeSignal.signal()
            }
        }
    }

    private func startBackgroundLoops() {
        let watchdog = Task { [weak self] in
            guard let self else { return }
            await self.runWatchdogLoop()
        }
        let renewal = Task { [weak self] in
            guard let self else { return }
            await self.runRenewalLoop()
        }
        let cancelled = state.withLock { $0.closing || $0.authorityLost }
        if cancelled {
            watchdog.cancel()
            renewal.cancel()
            return
        }
        tasks.withLock { $0 = (renewal: renewal, watchdog: watchdog) }
    }

    private func currentLocalDeadline() -> ContinuousClock.Instant? {
        let shardDeadline = state.withLock { state -> ContinuousClock.Instant? in
            guard !state.closing, !state.authorityLost else { return nil }
            return state.localValidUntil
        }
        guard let shardDeadline, shardDeadline > .now,
              let snapshot = qualification.snapshot()
        else { return nil }
        return min(shardDeadline, snapshot.validUntil)
    }

    private func runWatchdogLoop() async {
        while !Task.isCancelled {
            if state.withLock({ $0.closing || $0.authorityLost }) { return }
            guard let deadline = currentLocalDeadline() else {
                triggerAuthorityLost(reason: "Room Core local lease deadline elapsed before renewal")
                return
            }
            do {
                try await ContinuousClock().sleep(until: deadline)
            } catch {
                return
            }
        }
    }

    private func runRenewalLoop() async {
        let retryDelay: Duration = .milliseconds(max(50, min(200, LeasePolicy.milliseconds(leasePolicy.renewalInterval) / 2)))
        var waitDuration = leasePolicy.renewalInterval
        while !Task.isCancelled {
            await wakeSignal.wait(timeout: waitDuration)
            if Task.isCancelled || state.withLock({ $0.closing || $0.authorityLost }) { return }
            guard currentLocalDeadline() != nil else {
                triggerAuthorityLost(reason: "Room Core qualification expired prior to renewal attempt")
                return
            }
            do {
                let outcome = try await renewOnce()
                switch outcome {
                case .renewed:
                    waitDuration = leasePolicy.renewalInterval
                case .retrySoon:
                    waitDuration = retryDelay
                case .superseded(let reason):
                    triggerAuthorityLost(reason: reason)
                    return
                }
            } catch {
                if Task.isCancelled || state.withLock({ $0.closing || $0.authorityLost }) { return }
                logger.warning("Room Core writer lease renewal attempt failed; retrying within remaining TTL", metadata: [
                    "room_shard_id": .string(roomShardID),
                    "epoch": .stringConvertible(epoch),
                    "error": .string(String(describing: error)),
                ])
                waitDuration = retryDelay
            }
        }
    }

    private enum RenewalOutcome {
        case renewed
        case retrySoon
        case superseded(String)
    }

    private func renewOnce() async throws -> RenewalOutcome {
        var connection = state.withLock { $0.connection }
        if let existing = connection, existing.isClosed {
            state.withLock { state in
                if state.connection === existing {
                    state.connection = nil
                    state.cachedBackend = nil
                }
            }
            connection = nil
        }

        if connection == nil {
            guard currentLocalDeadline() != nil else {
                return .superseded("Room Core local lease expired while reconnecting control session")
            }
            let reconnected = try await connectionFactory()
            do {
                let locked = try await Self.tryAcquireAdvisoryLock(on: reconnected, objectID: lockObjectID, logger: logger)
                if !locked {
                    let row = try await Self.readWriterRow(on: reconnected, roomShardID: roomShardID, logger: logger)
                    try? await reconnected.close()
                    if row.epoch != Int64(epoch) || row.incarnation != identity.incarnationID || row.leaseExpired {
                        return .superseded("Room Core writer lease was superseded while reconnecting")
                    }
                    // Our previous control backend is still finishing kernel teardown in PostgreSQL.
                    return .retrySoon
                }
                let backend = try await Self.readCurrentBackendIdentity(on: reconnected, logger: logger)
                let installed = state.withLock { state -> Bool in
                    guard !state.closing, !state.authorityLost else { return false }
                    state.connection = reconnected
                    state.backendPID = backend.pid
                    state.cachedBackend = CachedBackendIdentity(
                        connectionID: ObjectIdentifier(reconnected),
                        pid: backend.pid,
                        backendStart: backend.backendStart
                    )
                    return true
                }
                guard installed else {
                    try? await reconnected.close()
                    return .retrySoon
                }
                attachCloseObserver(to: reconnected)
                connection = reconnected
            } catch {
                try? await reconnected.close()
                throw error
            }
        }

        guard let activeConnection = connection else { return .retrySoon }
        let activeConnectionID = ObjectIdentifier(activeConnection)
        let backend: (pid: Int32, backendStart: String)
        if let cached = state.withLock({ $0.cachedBackend }), cached.connectionID == activeConnectionID {
            backend = (pid: cached.pid, backendStart: cached.backendStart)
        } else {
            let queried = try await Self.readCurrentBackendIdentity(on: activeConnection, logger: logger)
            state.withLock { state in
                if state.connection === activeConnection {
                    state.backendPID = queried.pid
                    state.cachedBackend = CachedBackendIdentity(
                        connectionID: activeConnectionID,
                        pid: queried.pid,
                        backendStart: queried.backendStart
                    )
                }
            }
            backend = queried
        }
        let renewStarted = ContinuousClock.now
        let leaseMs = leasePolicy.leaseMilliseconds
        _ = try await activeConnection.query("BEGIN", logger: logger).collect()
        do {
            let epochs = try await activeConnection.query("""
                UPDATE im.room_core_writer
                SET backend_pid = \(backend.pid),
                    backend_start = \(backend.backendStart),
                    lease_expires_at = clock_timestamp() + (\(leaseMs)::bigint * INTERVAL '1 millisecond'),
                    updated_at = clock_timestamp()
                WHERE room_shard_id = \(roomShardID)
                  AND epoch = \(Int64(epoch))
                  AND incarnation = \(identity.incarnationID)
                  AND lease_expires_at > clock_timestamp()
                RETURNING epoch
                """, logger: logger).collect().map { try $0.decode(Int64.self) }
            guard epochs == [Int64(epoch)] else {
                _ = try? await activeConnection.query("ROLLBACK", logger: logger).collect()
                return .superseded("Room Core writer row no longer matches active epoch/incarnation")
            }
            _ = try await activeConnection.query("COMMIT", logger: logger).collect()
        } catch {
            _ = try? await activeConnection.query("ROLLBACK", logger: logger).collect()
            throw error
        }

        let nextValidUntil = renewStarted + leasePolicy.localValidityWindow
        let shardStillLive = state.withLock { state -> Bool in
            if state.connection === activeConnection {
                state.backendPID = backend.pid
            }
            guard !state.closing, !state.authorityLost, state.localValidUntil > .now else {
                return false
            }
            if nextValidUntil > state.localValidUntil {
                state.localValidUntil = nextValidUntil
            }
            return true
        }
        guard shardStillLive, qualification.renewLease(validUntil: nextValidUntil) else {
            return .superseded("Room Core local qualification expired before renewal completed")
        }
        return .renewed
    }

    private func triggerAuthorityLost(reason: String) {
        let connectionToClose = state.withLock { state -> (shouldFire: Bool, connection: PostgresConnection?) in
            guard !state.closing, !state.authorityLost else { return (false, nil) }
            state.authorityLost = true
            let conn = state.connection
            state.connection = nil
            state.cachedBackend = nil
            return (true, conn)
        }
        guard connectionToClose.shouldFire else { return }
        qualification.revoke()
        let runningTasks = tasks.withLock { current -> (Task<Void, Never>?, Task<Void, Never>?) in
            let copy = current
            current = (nil, nil)
            return copy
        }
        runningTasks.0?.cancel()
        runningTasks.1?.cancel()
        wakeSignal.signal()
        if let conn = connectionToClose.connection {
            let closeFuture: EventLoopFuture<Void> = conn.close()
            _ = closeFuture
        }
        logger.critical("\(reason)", metadata: [
            "room_shard_id": .string(roomShardID),
            "epoch": .stringConvertible(epoch),
            "incarnation": .string(identity.incarnationID.uuidString),
        ])
        onAuthorityLost()
    }

    // MARK: - PostgreSQL Takeover & Settlement Helpers

    private struct WriterRow {
        let epoch: Int64
        let hostID: String?
        let incarnation: UUID?
        let backendPID: Int32?
        let backendStart: String?
        let leaseExpired: Bool
        let remainingMilliseconds: Int64
    }

    private static func makeConnectionConfiguration(
        url: String,
        policy: PostgresRuntimePolicy,
        unixSocketPath: String?,
        applicationName: String
    ) throws -> PostgresConnection.Configuration {
        var sqlConfig = try SQLPostgresConfiguration(url: url)
        if let unixSocketPath {
            sqlConfig.coreConfiguration = .init(
                unixSocketPath: unixSocketPath,
                username: sqlConfig.coreConfiguration.username,
                password: sqlConfig.coreConfiguration.password,
                database: sqlConfig.coreConfiguration.database
            )
        }
        var configuration = sqlConfig.coreConfiguration
        configuration.options.connectTimeout = .milliseconds(Int64(policy.connectTimeoutMilliseconds))
        configuration.options.additionalStartupParameters += policy.startupParameters
        configuration.options.additionalStartupParameters.removeAll { $0.0 == "application_name" }
        configuration.options.additionalStartupParameters.append(("application_name", applicationName))
        return configuration
    }

    private static func verifyPreparedTransactionsDisabled(
        on connection: PostgresConnection,
        expectedApplicationName: String,
        logger: Logger
    ) async throws {
        let settings = try await connection.query("""
            SELECT current_setting('application_name'),
                   current_setting('max_prepared_transactions')::integer
            """, logger: logger).collect().map { try $0.decode((String, Int32).self) }
        guard let (appName, maxPrepared) = settings.first,
               appName == expectedApplicationName,
               maxPrepared == 0
        else {
            throw StartupError.preparedTransactionsUnsupported
        }
    }

    private static func seedWriterRowIfNeeded(
        on connection: PostgresConnection,
        roomShardID: String,
        logger: Logger
    ) async throws {
        _ = try await connection.query("""
            INSERT INTO im.room_core_writer (room_shard_id)
            VALUES (\(roomShardID))
            ON CONFLICT (room_shard_id) DO NOTHING
            """, logger: logger).collect()
    }

    private static func tryAcquireAdvisoryLock(
        on connection: PostgresConnection,
        objectID: Int32,
        logger: Logger
    ) async throws -> Bool {
        let lock = try await connection.query("""
            SELECT pg_try_advisory_lock(\(advisoryLockClassID), \(objectID))
            """, logger: logger).collect().map { try $0.decode(Bool.self) }
        return lock == [true]
    }

    private static func readCurrentBackendIdentity(
        on connection: PostgresConnection,
        logger: Logger
    ) async throws -> (pid: Int32, backendStart: String) {
        let rows = try await connection.query("""
            SELECT pg_backend_pid(), backend_start::text
            FROM pg_stat_activity
            WHERE pid = pg_backend_pid()
            """, logger: logger).collect().map { try $0.decode((Int32, String).self) }
        guard let identity = rows.first, !identity.1.isEmpty else {
            throw StartupError.writerLost
        }
        return (pid: identity.0, backendStart: identity.1)
    }

    private static func readWriterRow(
        on connection: PostgresConnection,
        roomShardID: String,
        logger: Logger
    ) async throws -> WriterRow {
        let rows = try await connection.query("""
            SELECT epoch,
                   host_id,
                   incarnation,
                   backend_pid,
                   backend_start,
                   (lease_expires_at IS NULL OR lease_expires_at <= clock_timestamp()) AS lease_expired,
                   CASE
                       WHEN lease_expires_at IS NULL OR lease_expires_at <= clock_timestamp() THEN 0::bigint
                       ELSE GREATEST(0::bigint, CEIL(EXTRACT(EPOCH FROM (lease_expires_at - clock_timestamp())) * 1000.0)::bigint)
                   END AS remaining_ms
            FROM im.room_core_writer
            WHERE room_shard_id = \(roomShardID)
            """, logger: logger).collect().map {
                try $0.decode((Int64, String?, UUID?, Int32?, String?, Bool, Int64).self)
            }
        guard let row = rows.first else {
            throw StartupError.invalidEpoch
        }
        return WriterRow(
            epoch: row.0,
            hostID: row.1,
            incarnation: row.2,
            backendPID: row.3,
            backendStart: row.4,
            leaseExpired: row.5,
            remainingMilliseconds: row.6
        )
    }

    private static func acquireAdvisoryLockWithExpiredTakeover(
        on connection: PostgresConnection,
        roomShardID: String,
        lockObjectID: Int32,
        identity: ActorHostIdentity,
        deadline: ContinuousClock.Instant,
        logger: Logger
    ) async throws {
        if try await tryAcquireAdvisoryLock(on: connection, objectID: lockObjectID, logger: logger) {
            return
        }

        let writer = try await readWriterRow(on: connection, roomShardID: roomShardID, logger: logger)
        guard let staleIncarnation = writer.incarnation,
              staleIncarnation != identity.incarnationID,
              writer.leaseExpired
        else {
            throw StartupError.writerAlreadyRunning
        }

        let staleMarker = "imva:" + staleIncarnation.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let holders = try await connection.query("""
            SELECT locks.pid,
                   COALESCE(activity.backend_start::text, ''),
                   COALESCE(activity.application_name, '')
            FROM pg_locks AS locks
            LEFT JOIN pg_stat_activity AS activity ON activity.pid = locks.pid
            WHERE locks.locktype = 'advisory'
              AND locks.database = (SELECT oid FROM pg_database WHERE datname = current_database())
              AND locks.classid = (\(advisoryLockClassID)::integer)::oid
              AND locks.objid = (\(lockObjectID)::integer)::oid
              AND locks.objsubid = 2
              AND locks.granted
            """, logger: logger).collect().map { try $0.decode((Int32, String, String).self) }

        // Only evict if the current advisory-lock holder is genuinely the expired writer's
        // backend (by exact backend_pid + backend_start or incarnation application_name).
        // If a different healthy contender already won the lock and is in the middle of
        // takeover, fail fast with writerAlreadyRunning instead of disturbing it.
        for (holderPID, holderStart, holderApp) in holders {
            let matchesRecordedBackend = writer.backendPID == holderPID
                && (writer.backendStart == nil || writer.backendStart == holderStart || holderStart.isEmpty)
            let matchesIncarnationApp = !holderApp.isEmpty && holderApp == staleMarker
            guard matchesRecordedBackend || matchesIncarnationApp else {
                throw StartupError.writerAlreadyRunning
            }
            try await terminateSpecificBackend(
                pid: holderPID,
                backendStart: holderStart,
                on: connection,
                deadline: deadline,
                logger: logger
            )
        }

        try await settleIncarnationBackends(
            incarnation: staleIncarnation,
            on: connection,
            deadline: deadline,
            logger: logger
        )

        guard try await tryAcquireAdvisoryLock(on: connection, objectID: lockObjectID, logger: logger) else {
            throw StartupError.writerAlreadyRunning
        }
    }

    private static func terminateSpecificBackend(
        pid: Int32,
        backendStart: String,
        on connection: PostgresConnection,
        deadline: ContinuousClock.Instant,
        logger: Logger
    ) async throws {
        while true {
            try Task.checkCancellation()
            let timeoutMs = try remainingTerminationSliceMilliseconds(until: deadline)
            let outcomes = try await connection.query("""
                SELECT pg_terminate_backend(pid, \(timeoutMs)::bigint)
                FROM pg_stat_activity
                WHERE pid = \(pid)
                  AND pid <> pg_backend_pid()
                  AND (\(backendStart) = '' OR backend_start::text = \(backendStart))
                """, logger: logger).collect().map { try $0.decode(Bool.self) }
            if outcomes.isEmpty { return }
            if outcomes == [true] {
                // Re-check in a fresh snapshot to guarantee the backend actually exited.
                let stillPresent = try await connection.query("""
                    SELECT 1::integer
                    FROM pg_stat_activity
                    WHERE pid = \(pid)
                      AND pid <> pg_backend_pid()
                      AND (\(backendStart) = '' OR backend_start::text = \(backendStart))
                    """, logger: logger).collect()
                if stillPresent.isEmpty { return }
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    private static func settleIncarnationBackends(
        incarnation: UUID,
        on connection: PostgresConnection,
        deadline: ContinuousClock.Instant,
        logger: Logger
    ) async throws {
        let marker = "imva:" + incarnation.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        while true {
            try Task.checkCancellation()
            let sessions = try await connection.query("""
                SELECT pid, backend_start::text
                FROM pg_stat_activity
                WHERE application_name = \(marker)
                  AND pid <> pg_backend_pid()
                ORDER BY pid
                """, logger: logger).collect().map { try $0.decode((Int32, String).self) }
            if sessions.isEmpty { return }
            for (pid, backendStart) in sessions {
                try Task.checkCancellation()
                let timeoutMs = try remainingTerminationSliceMilliseconds(until: deadline)
                _ = try await connection.query("""
                    SELECT pg_terminate_backend(pid, \(timeoutMs)::bigint)
                    FROM pg_stat_activity
                    WHERE pid = \(pid)
                      AND application_name = \(marker)
                      AND backend_start::text = \(backendStart)
                    """, logger: logger).collect()
            }
        }
    }

    private static func remainingTerminationSliceMilliseconds(until deadline: ContinuousClock.Instant) throws -> Int64 {
        let remaining = ContinuousClock.now.duration(to: deadline)
        let remainingMs = LeasePolicy.milliseconds(remaining)
        guard remainingMs > 0 else {
            throw StartupError.takeoverTimedOut
        }
        // Keep each pg_terminate_backend wait well below per-session statement_timeout (typically 2000ms).
        return max(50, min(400, remainingMs))
    }
}

private final class RenewalWakeSignal: Sendable {
    private struct State {
        var pending = false
        var waiter: CheckedContinuation<Void, Never>?
    }
    private let state = Mutex(State())

    func signal() {
        let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
            if let waiter = state.waiter {
                state.waiter = nil
                return waiter
            }
            state.pending = true
            return nil
        }
        waiter?.resume()
    }

    func wait(timeout: Duration) async {
        let immediate = state.withLock { state -> Bool in
            if state.pending {
                state.pending = false
                return true
            }
            return false
        }
        if immediate || Task.isCancelled { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        let resumeImmediately = self.state.withLock { state -> Bool in
                            if state.pending || Task.isCancelled {
                                state.pending = false
                                return true
                            }
                            state.waiter = continuation
                            return false
                        }
                        if resumeImmediately {
                            continuation.resume()
                        }
                    }
                } onCancel: {
                    self.signal()
                }
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                self.signal()
            }
            await group.next()
            group.cancelAll()
        }
    }
}
