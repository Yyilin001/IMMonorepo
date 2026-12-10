import Foundation
@testable import IMActorContracts
import IMServerContracts
import IMServerInfrastructure
import Logging
import NIOPosix
import PostgresKit
import PostgresNIO
import Synchronization
import Testing
@testable import IMServerApp

@Suite("Single Room Core writer lease & automatic takeover", .serialized)
struct GatewaySingleRoomCoreAuthorityTests {
    @Test("ActorServiceQualification tracks monotonic lease renewals and permanently latches on expiry")
    func qualificationMonotonicLeaseAndExpiryLatch() async throws {
        let qualification = try ActorServiceQualification(localNodeID: "core-a")
        let initialSnapshot = try #require(qualification.snapshot())
        let boundDeadline = ContinuousClock.now + .milliseconds(120)
        #expect(qualification.bindLease(validUntil: boundDeadline))
        let boundSnapshot = try #require(qualification.snapshot())
        #expect(boundSnapshot.generation == initialSnapshot.generation)
        #expect(boundSnapshot.validUntil == boundDeadline)

        let extendedDeadline = ContinuousClock.now + .milliseconds(220)
        #expect(qualification.renewLease(validUntil: extendedDeadline))
        let renewedSnapshot = try #require(qualification.snapshot())
        #expect(renewedSnapshot.generation == initialSnapshot.generation)
        #expect(renewedSnapshot.validUntil == extendedDeadline)

        try await Task.sleep(for: .milliseconds(260))
        #expect(qualification.snapshot() == nil)
        // Expired qualification must never resurrect even if a late renewal arrives.
        #expect(!qualification.renewLease(validUntil: .now + .seconds(10)))
        #expect(!qualification.bindLease(validUntil: .now + .seconds(10)))
        #expect(qualification.snapshot() == nil)
    }

    @Test("LeasePolicy rejects unsafe renewal, margin and takeover relationships")
    func leasePolicyValidation() throws {
        try GatewaySingleRoomCoreAuthority.LeasePolicy.default.validate()
        let invalidPolicies: [GatewaySingleRoomCoreAuthority.LeasePolicy] = [
            .init(leaseDuration: .milliseconds(400), renewalInterval: .milliseconds(100), safetyMargin: .milliseconds(100), takeoverTimeout: .seconds(2)),
            .init(leaseDuration: .seconds(2), renewalInterval: .seconds(1), safetyMargin: .seconds(2), takeoverTimeout: .seconds(5)),
            .init(leaseDuration: .seconds(2), renewalInterval: .milliseconds(1_600), safetyMargin: .milliseconds(500), takeoverTimeout: .seconds(5)),
            .init(leaseDuration: .seconds(5), renewalInterval: .seconds(1), safetyMargin: .seconds(1), takeoverTimeout: .seconds(4)),
        ]
        for bad in invalidPolicies {
            #expect(throws: GatewaySingleRoomCoreAuthority.StartupError.invalidLeasePolicy) {
                try bad.validate()
            }
        }
    }

    @Test("Active writer renews past initial TTL, blocks contenders, and hands off immediately on release",
          .timeLimit(.minutes(1)),
          .enabled(if: Self.configuredTestDatabaseURL != nil))
    func activeRenewalAndGracefulHandoff() async throws {
        try await withAuthorityDatabase { context in
            let fastLease = GatewaySingleRoomCoreAuthority.LeasePolicy(
                leaseDuration: .milliseconds(1_200),
                renewalInterval: .milliseconds(200),
                safetyMargin: .milliseconds(300),
                takeoverTimeout: .seconds(5)
            )
            let hostID = ActorHostID(uuid: UUID())
            let first = ActorHostIdentity(hostID: hostID, incarnationID: UUID())
            let second = ActorHostIdentity(hostID: hostID, incarnationID: UUID())
            let firstQualification = try ActorServiceQualification(localNodeID: "core-1")
            let lostCount = Mutex(0)

            let active = try await GatewaySingleRoomCoreAuthority.acquire(
                url: context.url,
                identity: first,
                eventLoop: context.eventLoop,
                policy: context.policy,
                leasePolicy: fastLease,
                qualification: firstQualification,
                logger: context.logger,
                onAuthorityLost: { lostCount.withLock { $0 += 1 } }
            )
            do {
                #expect(active.epoch == 1)
                // Survive well beyond the initial 1.2s TTL via automatic renewals.
                try await Task.sleep(for: .milliseconds(1_600))
                #expect(firstQualification.snapshot() != nil)
                #expect(lostCount.withLock { $0 } == 0)

                // Competing writer must fail fast while the active writer holds a live lease.
                await #expect(throws: GatewaySingleRoomCoreAuthority.StartupError.writerAlreadyRunning) {
                    let unexpected = try await GatewaySingleRoomCoreAuthority.acquire(
                        url: context.url,
                        identity: second,
                        eventLoop: context.eventLoop,
                        policy: context.policy,
                        leasePolicy: fastLease,
                        qualification: .standalone(),
                        logger: context.logger,
                        onAuthorityLost: {}
                    )
                    try await unexpected.release()
                }

                try await active.release()
            } catch {
                try? await active.release()
                throw error
            }

            let cleared = try await context.inspector.query("""
                SELECT epoch = 1 AND incarnation IS NULL AND lease_expires_at IS NULL
                FROM im.room_core_writer WHERE singleton
                """, logger: context.logger).collect().map { try $0.decode(Bool.self) }
            #expect(cleared == [true])

            let successor = try await GatewaySingleRoomCoreAuthority.acquire(
                url: context.url,
                identity: second,
                eventLoop: context.eventLoop,
                policy: context.policy,
                leasePolicy: fastLease,
                qualification: .standalone(),
                logger: context.logger,
                onAuthorityLost: {}
            )
            #expect(successor.epoch == 2)
            try await successor.release()
        }
    }

    @Test("Control PostgreSQL session drop self-heals within TTL without losing writer authority",
          .timeLimit(.minutes(1)),
          .enabled(if: Self.configuredTestDatabaseURL != nil))
    func transientControlConnectionDropSelfHeals() async throws {
        try await withAuthorityDatabase { context in
            let fastLease = GatewaySingleRoomCoreAuthority.LeasePolicy(
                leaseDuration: .milliseconds(1_800),
                renewalInterval: .milliseconds(200),
                safetyMargin: .milliseconds(400),
                takeoverTimeout: .seconds(5)
            )
            let identity = ActorHostIdentity(hostID: .init(uuid: UUID()), incarnationID: UUID())
            let qualification = try ActorServiceQualification(localNodeID: "core-jitter")
            let lostCount = Mutex(0)

            let authority = try await GatewaySingleRoomCoreAuthority.acquire(
                url: context.url,
                identity: identity,
                eventLoop: context.eventLoop,
                policy: context.policy,
                leasePolicy: fastLease,
                qualification: qualification,
                logger: context.logger,
                onAuthorityLost: { lostCount.withLock { $0 += 1 } }
            )
            do {
                let originalPID = try #require(authority.currentControlBackendPID)
                // Kill the dedicated control backend in PostgreSQL to simulate transient connection jitter.
                _ = try await context.inspector.query("""
                    SELECT pg_terminate_backend(\(originalPID), 500)
                    """, logger: context.logger).collect()

                // Wait until the renewal loop reconnects a fresh backend PID and renews past the original TTL.
                var reconnectedPID: Int32?
                for _ in 0..<40 {
                    try await Task.sleep(for: .milliseconds(60))
                    if let pid = authority.currentControlBackendPID, pid != originalPID {
                        reconnectedPID = pid
                        break
                    }
                }
                let newPID = try #require(reconnectedPID)
                #expect(newPID != originalPID)

                try await Task.sleep(for: .milliseconds(1_500))
                #expect(qualification.snapshot() != nil)
                #expect(lostCount.withLock { $0 } == 0)

                let rowMatches = try await context.inspector.query("""
                    SELECT epoch = 1
                       AND incarnation = \(identity.incarnationID)
                       AND backend_pid = \(newPID)
                       AND lease_expires_at > clock_timestamp()
                    FROM im.room_core_writer WHERE singleton
                    """, logger: context.logger).collect().map { try $0.decode(Bool.self) }
                #expect(rowMatches == [true])

                try await authority.release()
            } catch {
                try? await authority.release()
                throw error
            }
        }
    }

    @Test("Crashed writer and hung advisory-lock zombie are automatically settled and superseded",
          .timeLimit(.minutes(1)),
          .enabled(if: Self.configuredTestDatabaseURL != nil))
    func automaticTakeoverAfterCrashAndHungZombie() async throws {
        try await withAuthorityDatabase { context in
            let fastLease = GatewaySingleRoomCoreAuthority.LeasePolicy(
                leaseDuration: .milliseconds(1_200),
                renewalInterval: .milliseconds(200),
                safetyMargin: .milliseconds(300),
                takeoverTimeout: .seconds(5)
            )
            let hostID = ActorHostID(uuid: UUID())
            let crashed = ActorHostIdentity(hostID: hostID, incarnationID: UUID())
            let crashedMarker = ActorPostgresSessionIdentity.applicationName(crashed)

            // 1. Simulate a crashed Core: control lock is gone, lease still has ~350ms remaining,
            //    and a lingering pooled worker backend from the crashed incarnation is still open.
            var workerConfig = try SQLPostgresConfiguration(url: context.url).coreConfiguration
            workerConfig.options.additionalStartupParameters.append(("application_name", crashedMarker))
            let lingeringWorker = try await PostgresConnection.connect(
                on: context.eventLoop,
                configuration: workerConfig,
                id: 91,
                logger: context.logger
            )
            do {
                _ = try await context.inspector.query("""
                    UPDATE im.room_core_writer
                    SET epoch = 1,
                        host_id = \(crashed.hostID.rawValue),
                        incarnation = \(crashed.incarnationID),
                        backend_pid = 999999,
                        backend_start = 'crashed-backend',
                        lease_expires_at = clock_timestamp() + INTERVAL '350 milliseconds',
                        updated_at = clock_timestamp()
                    WHERE singleton
                    """, logger: context.logger).collect()

                let successorIdentity = ActorHostIdentity(hostID: hostID, incarnationID: UUID())
                let successor = try await GatewaySingleRoomCoreAuthority.acquire(
                    url: context.url,
                    identity: successorIdentity,
                    eventLoop: context.eventLoop,
                    policy: context.policy,
                    leasePolicy: fastLease,
                    qualification: .standalone(),
                    logger: context.logger,
                    onAuthorityLost: {}
                )
                #expect(successor.epoch == 2)

                let remainingCrashedSessions = try await context.inspector.query("""
                    SELECT count(*)::bigint FROM pg_stat_activity WHERE application_name = \(crashedMarker)
                    """, logger: context.logger).collect().map { try $0.decode(Int64.self) }
                #expect(remainingCrashedSessions == [0])
                try await successor.release()
            } catch {
                try? await lingeringWorker.close()
                throw error
            }
            try? await lingeringWorker.close()

            // 2. Simulate a hung/zombie writer: half-open TCP socket still holds advisory lock (1229805106, 1)
            //    in PostgreSQL while its TTL lease has expired, and verify automatic eviction + takeover.
            let zombieIdentity = ActorHostIdentity(hostID: hostID, incarnationID: UUID())
            var zombieConfig = try SQLPostgresConfiguration(url: context.url).coreConfiguration
            zombieConfig.options.additionalStartupParameters.append(
                ("application_name", ActorPostgresSessionIdentity.applicationName(zombieIdentity))
            )
            let zombieConnection = try await PostgresConnection.connect(
                on: context.eventLoop,
                configuration: zombieConfig,
                id: 92,
                logger: context.logger
            )
            do {
                let locked = try await zombieConnection.query("SELECT pg_try_advisory_lock(1229805106, 1)", logger: context.logger)
                    .collect().map { try $0.decode(Bool.self) }
                #expect(locked == [true])
                let zombieBackend = try #require(try await zombieConnection.query("""
                    SELECT pg_backend_pid(), backend_start::text FROM pg_stat_activity WHERE pid = pg_backend_pid()
                    """, logger: context.logger).collect().map { try $0.decode((Int32, String).self) }.first)

                _ = try await context.inspector.query("""
                    UPDATE im.room_core_writer
                    SET epoch = 2,
                        host_id = \(zombieIdentity.hostID.rawValue),
                        incarnation = \(zombieIdentity.incarnationID),
                        backend_pid = \(zombieBackend.0),
                        backend_start = \(zombieBackend.1),
                        lease_expires_at = clock_timestamp() - INTERVAL '100 milliseconds',
                        updated_at = clock_timestamp()
                    WHERE singleton
                    """, logger: context.logger).collect()

                let thirdIdentity = ActorHostIdentity(hostID: hostID, incarnationID: UUID())
                let thirdQualification = try ActorServiceQualification(localNodeID: "core-3")
                let thirdLost = Mutex(0)
                let third = try await GatewaySingleRoomCoreAuthority.acquire(
                    url: context.url,
                    identity: thirdIdentity,
                    eventLoop: context.eventLoop,
                    policy: context.policy,
                    leasePolicy: fastLease,
                    qualification: thirdQualification,
                    logger: context.logger,
                    onAuthorityLost: { thirdLost.withLock { $0 += 1 } }
                )
                #expect(third.epoch == 3)
                #expect(thirdQualification.snapshot() != nil)

                // 3. Also verify local watchdog self-fencing if a writer's DB row is invalidated / lost.
                _ = try await context.inspector.query("""
                    UPDATE im.room_core_writer
                    SET host_id = NULL, incarnation = NULL, backend_pid = NULL, backend_start = NULL, lease_expires_at = NULL
                    WHERE singleton
                    """, logger: context.logger).collect()
                for _ in 0..<40 {
                    if thirdQualification.snapshot() == nil && thirdLost.withLock({ $0 }) == 1 {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(50))
                }
                #expect(thirdQualification.snapshot() == nil)
                #expect(thirdLost.withLock { $0 } == 1)
                await #expect(throws: GatewaySingleRoomCoreAuthority.StartupError.writerLost) {
                    try await third.release()
                }
            } catch {
                try? await zombieConnection.close()
                throw error
            }
            try? await zombieConnection.close()
        }
    }

    // MARK: - Test Fixture

    private static var configuredTestDatabaseURL: String? {
        let env = ProcessInfo.processInfo.environment
        if let dedicated = env["IM_ROOM_CORE_AUTHORITY_TEST_DATABASE_URL"], !dedicated.isEmpty {
            return dedicated
        }
        if env["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1" {
            return env["IM_POSTGRES_TEST_CONTROL_DATABASE_URL"] ?? env["IM_POSTGRES_TEST_DATABASE_URL"]
        }
        return nil
    }

    private struct AuthorityTestContext {
        let url: String
        let policy: PostgresRuntimePolicy
        let eventLoop: any EventLoop
        let inspector: PostgresConnection
        let logger: Logger
    }

    private func withAuthorityDatabase(_ body: (AuthorityTestContext) async throws -> Void) async throws {
        let env = ProcessInfo.processInfo.environment
        let dedicatedURL = env["IM_ROOM_CORE_AUTHORITY_TEST_DATABASE_URL"]
        let ownsSchema = (dedicatedURL == nil || dedicatedURL?.isEmpty == true)
        let url = try #require(Self.configuredTestDatabaseURL)
        let policy = try PostgresRuntimePolicy(environment: AuthorityTestEnvironment(values: [
            "IM_DATABASE_EVENT_LOOP_THREADS": "1",
            "IM_DATABASE_MAX_CONNECTIONS_PER_EVENT_LOOP": "4",
            "IM_DATABASE_MAX_TOTAL_CONNECTIONS": "4",
            "IM_DATABASE_CONNECT_TIMEOUT_MS": "2000",
            "IM_DATABASE_POOL_TIMEOUT_MS": "1000",
            "IM_DATABASE_STATEMENT_TIMEOUT_MS": "2000",
            "IM_DATABASE_LOCK_TIMEOUT_MS": "1000",
            "IM_DATABASE_IDLE_TRANSACTION_TIMEOUT_MS": "2000",
        ]))
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let eventLoop = group.next()
        let logger = Logger(label: "test.room-core-authority")
        let inspector = try await PostgresConnection.connect(
            on: eventLoop,
            configuration: SQLPostgresConfiguration(url: url).coreConfiguration,
            id: 100,
            logger: logger
        )
        do {
            if ownsSchema {
                _ = try await inspector.query("DROP SCHEMA IF EXISTS im CASCADE", logger: logger).collect()
                _ = try await inspector.query("CREATE SCHEMA im", logger: logger).collect()
                _ = try await inspector.query("""
                    CREATE TABLE im.room_core_writer (
                        singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
                        epoch bigint NOT NULL DEFAULT 0 CHECK (epoch BETWEEN 0 AND 2147483647),
                        host_id text CONSTRAINT room_core_writer_host_id_check CHECK (host_id IS NULL OR octet_length(host_id) BETWEEN 1 AND 128),
                        incarnation uuid,
                        backend_pid integer CONSTRAINT room_core_writer_backend_pid_check CHECK (backend_pid IS NULL OR backend_pid > 0),
                        backend_start text CONSTRAINT room_core_writer_backend_start_check CHECK (backend_start IS NULL OR octet_length(backend_start) BETWEEN 1 AND 64),
                        lease_expires_at timestamp with time zone CONSTRAINT room_core_writer_lease_expires_at_check CHECK (lease_expires_at IS NULL OR isfinite(lease_expires_at)),
                        updated_at timestamp with time zone NOT NULL DEFAULT CURRENT_TIMESTAMP CONSTRAINT room_core_writer_updated_at_check CHECK (isfinite(updated_at)),
                        CONSTRAINT room_core_writer_lease_state_check CHECK (
                            (incarnation IS NULL AND host_id IS NULL AND backend_pid IS NULL AND backend_start IS NULL AND lease_expires_at IS NULL)
                            OR (incarnation IS NOT NULL AND host_id IS NOT NULL AND backend_pid IS NOT NULL AND backend_start IS NOT NULL AND lease_expires_at IS NOT NULL)
                        )
                    )
                    """, logger: logger).collect()
                _ = try await inspector.query("INSERT INTO im.room_core_writer DEFAULT VALUES", logger: logger).collect()
            } else {
                _ = try await inspector.query("""
                    UPDATE im.room_core_writer
                    SET epoch = 0, host_id = NULL, incarnation = NULL, backend_pid = NULL, backend_start = NULL, lease_expires_at = NULL, updated_at = clock_timestamp()
                    WHERE singleton
                    """, logger: logger).collect()
            }

            try await body(.init(
                url: url,
                policy: policy,
                eventLoop: eventLoop,
                inspector: inspector,
                logger: logger
            ))

            if ownsSchema {
                _ = try? await inspector.query("DROP SCHEMA IF EXISTS im CASCADE", logger: logger).collect()
            }
            try await inspector.close()
            try await group.shutdownGracefully()
        } catch {
            if ownsSchema {
                _ = try? await inspector.query("DROP SCHEMA IF EXISTS im CASCADE", logger: logger).collect()
            }
            try? await inspector.close()
            try? await group.shutdownGracefully()
            throw error
        }
    }
}

private struct AuthorityTestEnvironment: RuntimeEnvironment {
    let values: [String: String]
    func value(for key: String) -> String? { values[key] }
}
