import Foundation
import IMServerInfrastructure
import Logging
import NIOCore
import PostgresKit
import PostgresNIO
import Synchronization

/// Coordinates dynamic leader election for shared multi-Core background workers
/// using PostgreSQL session advisory locks on a single dedicated control session.
///
/// - Single-Core deployments (`alwaysLeader()`): bypasses PostgreSQL completely
///   and always returns `true` for every work key (zero overhead).
/// - Multi-Core deployments (`postgres(...)`): maintains one dedicated PostgreSQL
///   connection per Core. Preferred work items attempt `pg_try_advisory_lock`
///   immediately; standby work items wait a short grace period and then poll
///   periodically. If the active Core crashes or disconnects, PostgreSQL releases
///   its session advisory locks immediately and a standby Core takes over on the
///   next poll tick.
final class PostgresWorkerLeaderGate: Sendable {
    struct WorkItem: Sendable, Hashable {
        let key: String
        let preferred: Bool
    }

    static let advisoryLockClassID: Int32 = 1_229_805_107

    /// Deterministic cross-process 32-bit FNV-1a hash used as PostgreSQL advisory lock object ID.
    package static func advisoryLockObjectID(for workKey: String) -> Int32 {
        var hash: UInt32 = 2_166_136_261
        for byte in workKey.utf8 {
            hash ^= UInt32(byte)
            hash &*= 16_777_619
        }
        return Int32(bitPattern: hash)
    }

    private struct State {
        var connection: PostgresConnection?
        var heldKeys: Set<String> = []
        var stopped = false
    }

    private let alwaysLead: Bool
    private let workItems: [WorkItem]
    private let connectionFactory: (@Sendable () async throws -> PostgresConnection)?
    private let pollInterval: Duration
    private let standbyGraceInterval: Duration
    private let logger: Logger?
    private let state: Mutex<State>

    private init(
        alwaysLead: Bool,
        workItems: [WorkItem],
        connectionFactory: (@Sendable () async throws -> PostgresConnection)?,
        pollInterval: Duration,
        standbyGraceInterval: Duration,
        logger: Logger?
    ) {
        self.alwaysLead = alwaysLead
        self.workItems = workItems
        self.connectionFactory = connectionFactory
        self.pollInterval = pollInterval
        self.standbyGraceInterval = standbyGraceInterval
        self.logger = logger
        self.state = Mutex(State())
    }

    /// Single-Core fast path: always reports leadership with zero database overhead.
    static func alwaysLeader() -> PostgresWorkerLeaderGate {
        PostgresWorkerLeaderGate(
            alwaysLead: true,
            workItems: [],
            connectionFactory: nil,
            pollInterval: .seconds(2),
            standbyGraceInterval: .zero,
            logger: nil
        )
    }

    /// Multi-Core PostgreSQL advisory-lock leader gate.
    static func postgres(
        url: String,
        eventLoop: any EventLoop,
        policy: PostgresRuntimePolicy,
        unixSocketPath: String? = nil,
        applicationName: String? = nil,
        workItems: [WorkItem],
        pollInterval: Duration = .seconds(2),
        standbyGraceInterval: Duration = .seconds(2),
        logger: Logger
    ) throws -> PostgresWorkerLeaderGate {
        guard !workItems.isEmpty else {
            return .alwaysLeader()
        }
        let connectionConfiguration = try makeConnectionConfiguration(
            url: url,
            policy: policy,
            unixSocketPath: unixSocketPath,
            applicationName: applicationName
        )
        let connectionIDCounter = Atomic<Int>(0)
        let factory: @Sendable () async throws -> PostgresConnection = {
            let nextID = connectionIDCounter.wrappingAdd(1, ordering: .relaxed).oldValue
            return try await PostgresConnection.connect(
                on: eventLoop,
                configuration: connectionConfiguration,
                id: nextID,
                logger: logger
            )
        }
        return PostgresWorkerLeaderGate(
            alwaysLead: false,
            workItems: workItems,
            connectionFactory: factory,
            pollInterval: pollInterval,
            standbyGraceInterval: standbyGraceInterval,
            logger: logger
        )
    }

    /// Returns whether this Core currently holds the advisory lock for `workKey`.
    func isLeader(workKey: String) -> Bool {
        if alwaysLead { return true }
        return state.withLock { !$0.stopped && $0.heldKeys.contains(workKey) }
    }

    /// Runs the background advisory-lock acquisition and liveness loop until cancelled or released.
    func runElectionLoop() async {
        guard !alwaysLead, let connectionFactory else { return }
        let startedAt = ContinuousClock.now
        while !Task.isCancelled && !state.withLock({ $0.stopped }) {
            do {
                let connection = try await ensureConnection(factory: connectionFactory)
                if Task.isCancelled || state.withLock({ $0.stopped }) { break }

                let now = ContinuousClock.now
                let standbyEligible = now >= startedAt + standbyGraceInterval
                let currentlyHeld = state.withLock { $0.heldKeys }
                let candidates = workItems.filter { item in
                    !currentlyHeld.contains(item.key) && (item.preferred || standbyEligible)
                }

                if !candidates.isEmpty {
                    for item in candidates {
                        if Task.isCancelled || state.withLock({ $0.stopped }) { break }
                        let objectID = Self.advisoryLockObjectID(for: item.key)
                        let acquired = try await tryAcquireAdvisoryLock(
                            on: connection,
                            objectID: objectID
                        )
                        if acquired {
                            let recorded = state.withLock { state -> Bool in
                                guard !state.stopped, state.connection === connection else { return false }
                                return state.heldKeys.insert(item.key).inserted
                            }
                            if recorded {
                                logger?.notice("Acquired background worker advisory lock", metadata: [
                                    "work_key": .string(item.key),
                                    "preferred": .stringConvertible(item.preferred),
                                    "lock_object_id": .stringConvertible(objectID),
                                ])
                            }
                        }
                    }
                } else if !currentlyHeld.isEmpty {
                    // Lightweight liveness ping to surface silently dropped TCP sockets promptly.
                    _ = try await connection.query("SELECT 1", logger: logger ?? Logger(label: "im.worker.leader_gate")).collect()
                }
            } catch is CancellationError {
                break
            } catch {
                if Task.isCancelled || state.withLock({ $0.stopped }) { break }
                logger?.warning("Background worker leader gate poll failed; dropping cached leadership until reconnect", metadata: [
                    "error": .string(String(describing: error)),
                ])
                await dropConnection()
            }

            do {
                try await Task.sleep(for: pollInterval)
            } catch {
                break
            }
        }
        await release()
    }

    /// Stops election, clears all local leadership state, and closes the PG session
    /// so standby Cores can acquire the advisory locks immediately.
    func release() async {
        let connection = state.withLock { state -> PostgresConnection? in
            state.stopped = true
            state.heldKeys.removeAll()
            let existing = state.connection
            state.connection = nil
            return existing
        }
        if let connection {
            let closeFuture: EventLoopFuture<Void> = connection.close()
            try? await closeFuture.get()
        }
    }

    // MARK: - Private Helpers

    private func ensureConnection(
        factory: @Sendable () async throws -> PostgresConnection
    ) async throws -> PostgresConnection {
        if let existing = state.withLock({ $0.connection }), !existing.isClosed {
            return existing
        }
        await dropConnection()
        let fresh = try await factory()
        let installed = state.withLock { state -> Bool in
            guard !state.stopped else { return false }
            state.connection = fresh
            state.heldKeys.removeAll()
            return true
        }
        guard installed else {
            let closeFuture: EventLoopFuture<Void> = fresh.close()
            try? await closeFuture.get()
            throw CancellationError()
        }
        attachCloseObserver(to: fresh)
        return fresh
    }

    private func attachCloseObserver(to connection: PostgresConnection) {
        connection.closeFuture.whenComplete { [weak self] _ in
            guard let self else { return }
            let droppedCount = self.state.withLock { state -> Int in
                guard state.connection === connection else { return 0 }
                let count = state.heldKeys.count
                state.connection = nil
                state.heldKeys.removeAll()
                return count
            }
            if droppedCount > 0 {
                self.logger?.warning("Background worker leader gate session closed; leadership suspended until reconnect", metadata: [
                    "released_locks": .stringConvertible(droppedCount),
                ])
            }
        }
    }

    private func dropConnection() async {
        let existing = state.withLock { state -> PostgresConnection? in
            state.heldKeys.removeAll()
            let conn = state.connection
            state.connection = nil
            return conn
        }
        if let existing {
            let closeFuture: EventLoopFuture<Void> = existing.close()
            try? await closeFuture.get()
        }
    }

    private func tryAcquireAdvisoryLock(
        on connection: PostgresConnection,
        objectID: Int32
    ) async throws -> Bool {
        let log = logger ?? Logger(label: "im.worker.leader_gate")
        let rows = try await connection.query("""
            SELECT pg_try_advisory_lock(\(Self.advisoryLockClassID), \(objectID))
            """, logger: log).collect().map { try $0.decode(Bool.self) }
        return rows == [true]
    }

    private static func makeConnectionConfiguration(
        url: String,
        policy: PostgresRuntimePolicy,
        unixSocketPath: String?,
        applicationName: String?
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
        if let applicationName {
            configuration.options.additionalStartupParameters.removeAll { $0.0 == "application_name" }
            configuration.options.additionalStartupParameters.append(("application_name", applicationName))
        }
        return configuration
    }
}
