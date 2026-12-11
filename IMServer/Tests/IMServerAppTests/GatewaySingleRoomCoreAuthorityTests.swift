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

@Suite("Per-shard Room Core writer lease & automatic takeover", .serialized)
struct GatewaySingleRoomCoreAuthorityTests {
    @Test("Multi-Core user shard projection ownership assigns each physical DB to exactly one Core")
    func multiCoreUserShardOwnershipIsExclusiveAndBalanced() {
        let twoCores = ["core1", "core0"]
        // Single shared user DB (index 0): only canonical core0 owns it.
        #expect(GatewayOwnerMaintenanceAssembly.ownsWorkItem(index: 0, localServiceID: "core0", hostServiceIDs: twoCores))
        #expect(!GatewayOwnerMaintenanceAssembly.ownsWorkItem(index: 0, localServiceID: "core1", hostServiceIDs: twoCores))
        // Second physical user DB (index 1): core1 owns it.
        #expect(!GatewayOwnerMaintenanceAssembly.ownsWorkItem(index: 1, localServiceID: "core0", hostServiceIDs: twoCores))
        #expect(GatewayOwnerMaintenanceAssembly.ownsWorkItem(index: 1, localServiceID: "core1", hostServiceIDs: twoCores))
        // Single-Core topology owns all work items.
        #expect(GatewayOwnerMaintenanceAssembly.ownsWorkItem(index: 0, localServiceID: "gateway", hostServiceIDs: ["gateway"]))
        #expect(GatewayOwnerMaintenanceAssembly.ownsWorkItem(index: 1, localServiceID: "gateway", hostServiceIDs: ["gateway"]))
    }

    @Test("PostgresWorkerLeaderGate alwaysLeader fast-path and deterministic lock IDs")
    func workerLeaderGateAlwaysLeaderAndLockIDDerivation() async {
        let singleCore = PostgresWorkerLeaderGate.alwaysLeader()
        #expect(singleCore.isLeader(workKey: GatewayOwnerMaintenanceAssembly.userShardWorkKey(index: 0)))
        #expect(singleCore.isLeader(workKey: GatewayOwnerMaintenanceAssembly.userStateWorkKey))
        #expect(singleCore.isLeader(workKey: GatewayOwnerMaintenanceAssembly.roomCDCWorkKey(databaseURL: "postgres://primary")))
        await singleCore.runElectionLoop()
        await singleCore.release()

        let keys = [
            GatewayOwnerMaintenanceAssembly.userShardWorkKey(index: 0),
            GatewayOwnerMaintenanceAssembly.userShardWorkKey(index: 1),
            GatewayOwnerMaintenanceAssembly.userStateWorkKey,
            GatewayOwnerMaintenanceAssembly.roomCDCWorkKey(databaseURL: "postgres://primary"),
            GatewayOwnerMaintenanceAssembly.roomCDCWorkKey(databaseURL: "postgres://secondary"),
        ]
        var seen = Set<Int32>()
        for key in keys {
            let lockID = PostgresWorkerLeaderGate.advisoryLockObjectID(for: key)
            #expect(lockID == PostgresWorkerLeaderGate.advisoryLockObjectID(for: key))
            #expect(seen.insert(lockID).inserted)
        }
    }

    @Test("PostgresWorkerLeaderGate hands off advisory locks to standby Core when primary releases",
          .timeLimit(.minutes(1)),
          .enabled(if: Self.configuredTestDatabaseURL != nil))
    func workerLeaderGateStandbyTakeoverOnPrimaryRelease() async throws {
        try await withAuthorityDatabase { context in
            let suffix = UUID().uuidString
            let shardKey = "user-shard:0:\(suffix)"
            let stateKey = "user-state-outbox:\(suffix)"

            let primary = try PostgresWorkerLeaderGate.postgres(
                url: context.url,
                eventLoop: context.eventLoop,
                policy: context.policy,
                workItems: [
                    .init(key: shardKey, preferred: true),
                    .init(key: stateKey, preferred: true),
                ],
                pollInterval: .milliseconds(80),
                standbyGraceInterval: .milliseconds(250),
                logger: context.logger
            )
            let standby = try PostgresWorkerLeaderGate.postgres(
                url: context.url,
                eventLoop: context.eventLoop,
                policy: context.policy,
                workItems: [
                    .init(key: shardKey, preferred: false),
                    .init(key: stateKey, preferred: false),
                ],
                pollInterval: .milliseconds(80),
                standbyGraceInterval: .milliseconds(250),
                logger: context.logger
            )

            let primaryTask = Task { await primary.runElectionLoop() }
            let standbyTask = Task { await standby.runElectionLoop() }

            func waitUntil(timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws -> Bool {
                let deadline = ContinuousClock.now + timeout
                while ContinuousClock.now < deadline {
                    if condition() { return true }
                    try await Task.sleep(for: .milliseconds(30))
                }
                return condition()
            }

            do {
                let primaryAcquired = try await waitUntil {
                    primary.isLeader(workKey: shardKey) && primary.isLeader(workKey: stateKey)
                }
                #expect(primaryAcquired)

                // Even after standby's grace period elapses, primary remains the sole leader.
                try await Task.sleep(for: .milliseconds(400))
                #expect(primary.isLeader(workKey: shardKey))
                #expect(primary.isLeader(workKey: stateKey))
                #expect(!standby.isLeader(workKey: shardKey))
                #expect(!standby.isLeader(workKey: stateKey))

                // Simulate primary crash/shutdown by releasing its PG session advisory locks.
                primaryTask.cancel()
                await primary.release()
                await primaryTask.value
                #expect(!primary.isLeader(workKey: shardKey))
                #expect(!primary.isLeader(workKey: stateKey))

                // Standby acquires both locks automatically on its next poll tick.
                let standbyTookOver = try await waitUntil {
                    standby.isLeader(workKey: shardKey) && standby.isLeader(workKey: stateKey)
                }
                #expect(standbyTookOver)

                standbyTask.cancel()
                await standby.release()
                await standbyTask.value
            } catch {
                primaryTask.cancel()
                standbyTask.cancel()
                await primary.release()
                await standby.release()
                await primaryTask.value
                await standbyTask.value
                throw error
            }
        }
    }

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

    @Test("LeasePolicy and per-shard advisoryLockObjectID derivation")
    func leasePolicyAndAdvisoryLockDerivation() throws {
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

        var objectIDs = Set<Int32>()
        var hasPositive = false
        var hasNegative = false
        for index in 0..<64 {
            let shardID = String(format: "rooms-%02d", index)
            let lockID = GatewaySingleRoomCoreAuthority.advisoryLockObjectID(for: shardID)
            #expect(lockID == GatewaySingleRoomCoreAuthority.advisoryLockObjectID(for: shardID))
            #expect(objectIDs.insert(lockID).inserted)
            if lockID >= 0 { hasPositive = true } else { hasNegative = true }
        }
        #expect(hasPositive)
        #expect(hasNegative)
    }

    @Test("Active writer renews past initial TTL, blocks contenders, and hands off immediately on release",
          .timeLimit(.minutes(1)),
          .enabled(if: Self.configuredTestDatabaseURL != nil))
    func activeRenewalAndGracefulHandoff() async throws {
        try await withAuthorityDatabase { context in
            let shardID = "rooms-primary"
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

            for invalidShardID in ["", "   ", String(repeating: "s", count: 129)] {
                await #expect(throws: GatewaySingleRoomCoreAuthority.StartupError.invalidLeasePolicy) {
                    _ = try await GatewaySingleRoomCoreAuthority.acquire(
                        url: context.url,
                        roomShardID: invalidShardID,
                        identity: first,
                        eventLoop: context.eventLoop,
                        policy: context.policy,
                        leasePolicy: fastLease,
                        qualification: .standalone(),
                        logger: context.logger,
                        onAuthorityLost: {}
                    )
                }
            }

            let active = try await GatewaySingleRoomCoreAuthority.acquire(
                url: context.url,
                roomShardID: shardID,
                identity: first,
                eventLoop: context.eventLoop,
                policy: context.policy,
                leasePolicy: fastLease,
                qualification: firstQualification,
                logger: context.logger,
                onAuthorityLost: { lostCount.withLock { $0 += 1 } }
            )
            do {
                #expect(active.roomShardID == shardID)
                #expect(active.epoch == 1)
                // Survive well beyond the initial 1.2s TTL via automatic renewals.
                try await Task.sleep(for: .milliseconds(1_600))
                #expect(firstQualification.snapshot() != nil)
                #expect(lostCount.withLock { $0 } == 0)

                // Competing writer on the same shard must fail fast while the active writer holds a live lease.
                await #expect(throws: GatewaySingleRoomCoreAuthority.StartupError.writerAlreadyRunning) {
                    let unexpected = try await GatewaySingleRoomCoreAuthority.acquire(
                        url: context.url,
                        roomShardID: shardID,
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
                FROM im.room_core_writer WHERE room_shard_id = \(shardID)
                """, logger: context.logger).collect().map { try $0.decode(Bool.self) }
            #expect(cleared == [true])

            let successor = try await GatewaySingleRoomCoreAuthority.acquire(
                url: context.url,
                roomShardID: shardID,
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
            let shardID = "rooms-primary"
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
                roomShardID: shardID,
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
                    FROM im.room_core_writer WHERE room_shard_id = \(shardID)
                    """, logger: context.logger).collect().map { try $0.decode(Bool.self) }
                #expect(rowMatches == [true])

                try await authority.release()
            } catch {
                try? await authority.release()
                throw error
            }
        }
    }

    @Test("Crashed writer and hung advisory-lock zombie (including negative Int32 lock hash) are automatically settled and superseded",
          .timeLimit(.minutes(1)),
          .enabled(if: Self.configuredTestDatabaseURL != nil))
    func automaticTakeoverAfterCrashAndHungZombie() async throws {
        try await withAuthorityDatabase { context in
            // Pick a shard whose SHA-256 advisoryLockObjectID is negative Int32 to exercise signed->oid pg_locks matching!
            let shardID: String = (0..<64)
                .map { String(format: "rooms-%02d", $0) }
                .first(where: { GatewaySingleRoomCoreAuthority.advisoryLockObjectID(for: $0) < 0 }) ?? "rooms-primary"
            let lockClassID = GatewaySingleRoomCoreAuthority.advisoryLockClassID
            let lockObjectID = GatewaySingleRoomCoreAuthority.advisoryLockObjectID(for: shardID)
            #expect(lockObjectID < 0)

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
                    INSERT INTO im.room_core_writer (
                        room_shard_id, epoch, host_id, incarnation, backend_pid, backend_start, lease_expires_at, updated_at
                    ) VALUES (
                        \(shardID), 1, \(crashed.hostID.rawValue), \(crashed.incarnationID), 999999, 'crashed-backend',
                        clock_timestamp() + INTERVAL '350 milliseconds', clock_timestamp()
                    )
                    """, logger: context.logger).collect()

                let successorIdentity = ActorHostIdentity(hostID: hostID, incarnationID: UUID())
                let successor = try await GatewaySingleRoomCoreAuthority.acquire(
                    url: context.url,
                    roomShardID: shardID,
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

            // 2. Simulate a hung/zombie writer: half-open TCP socket still holds advisory lock (lockClassID, lockObjectID)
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
                let locked = try await zombieConnection.query("""
                    SELECT pg_try_advisory_lock(\(lockClassID), \(lockObjectID))
                    """, logger: context.logger).collect().map { try $0.decode(Bool.self) }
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
                    WHERE room_shard_id = \(shardID)
                    """, logger: context.logger).collect()

                let thirdIdentity = ActorHostIdentity(hostID: hostID, incarnationID: UUID())
                let thirdQualification = try ActorServiceQualification(localNodeID: "core-3")
                let thirdLost = Mutex(0)
                let third = try await GatewaySingleRoomCoreAuthority.acquire(
                    url: context.url,
                    roomShardID: shardID,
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
                    WHERE room_shard_id = \(shardID)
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

    @Test("Co-located shards rooms-00 and rooms-01 on the same PostgreSQL database acquire, renew, and fail over independently",
          .timeLimit(.minutes(1)),
          .enabled(if: Self.configuredTestDatabaseURL != nil))
    func colocatedShardsAcquireRenewAndFailOverIndependently() async throws {
        try await withAuthorityDatabase { context in
            let fastLease = GatewaySingleRoomCoreAuthority.LeasePolicy(
                leaseDuration: .milliseconds(1_400),
                renewalInterval: .milliseconds(200),
                safetyMargin: .milliseconds(300),
                takeoverTimeout: .seconds(5)
            )
            let hostA1 = ActorHostIdentity(hostID: .init(uuid: UUID()), incarnationID: UUID())
            let hostB1 = ActorHostIdentity(hostID: .init(uuid: UUID()), incarnationID: UUID())
            let qualA1 = try ActorServiceQualification(localNodeID: "core-a")
            let qualB1 = try ActorServiceQualification(localNodeID: "core-b")
            let lostA1 = Mutex(0)
            let lostB1 = Mutex(0)

            let shard0 = try await GatewaySingleRoomCoreAuthority.acquire(
                url: context.url,
                roomShardID: "rooms-00",
                identity: hostA1,
                eventLoop: context.eventLoop,
                policy: context.policy,
                leasePolicy: fastLease,
                qualification: qualA1,
                logger: context.logger,
                onAuthorityLost: { lostA1.withLock { $0 += 1 } }
            )
            let shard1 = try await GatewaySingleRoomCoreAuthority.acquire(
                url: context.url,
                roomShardID: "rooms-01",
                identity: hostB1,
                eventLoop: context.eventLoop,
                policy: context.policy,
                leasePolicy: fastLease,
                qualification: qualB1,
                logger: context.logger,
                onAuthorityLost: { lostB1.withLock { $0 += 1 } }
            )
            do {
                #expect(shard0.epoch == 1)
                #expect(shard1.epoch == 1)
                let shard1OriginalPID = try #require(shard1.currentControlBackendPID)

                // Both co-located shards renew independently past initial TTL.
                try await Task.sleep(for: .milliseconds(1_600))
                #expect(qualA1.snapshot() != nil)
                #expect(qualB1.snapshot() != nil)
                #expect(lostA1.withLock { $0 } == 0)
                #expect(lostB1.withLock { $0 } == 0)

                // Release shard0 and simulate a zombie holding rooms-00's advisory lock,
                // then fail over rooms-00 while rooms-01 stays completely undisturbed!
                try await shard0.release()

                let zombie0Identity = ActorHostIdentity(hostID: hostA1.hostID, incarnationID: UUID())
                var zombie0Config = try SQLPostgresConfiguration(url: context.url).coreConfiguration
                zombie0Config.options.additionalStartupParameters.append(
                    ("application_name", ActorPostgresSessionIdentity.applicationName(zombie0Identity))
                )
                let zombie0Conn = try await PostgresConnection.connect(
                    on: context.eventLoop,
                    configuration: zombie0Config,
                    id: 95,
                    logger: context.logger
                )
                do {
                    let lock0 = GatewaySingleRoomCoreAuthority.advisoryLockObjectID(for: "rooms-00")
                    let locked = try await zombie0Conn.query("""
                        SELECT pg_try_advisory_lock(\(GatewaySingleRoomCoreAuthority.advisoryLockClassID), \(lock0))
                        """, logger: context.logger).collect().map { try $0.decode(Bool.self) }
                    #expect(locked == [true])
                    let zBackend = try #require(try await zombie0Conn.query("""
                        SELECT pg_backend_pid(), backend_start::text FROM pg_stat_activity WHERE pid = pg_backend_pid()
                        """, logger: context.logger).collect().map { try $0.decode((Int32, String).self) }.first)

                    _ = try await context.inspector.query("""
                        UPDATE im.room_core_writer
                        SET epoch = 1,
                            host_id = \(zombie0Identity.hostID.rawValue),
                            incarnation = \(zombie0Identity.incarnationID),
                            backend_pid = \(zBackend.0),
                            backend_start = \(zBackend.1),
                            lease_expires_at = clock_timestamp() - INTERVAL '50 milliseconds',
                            updated_at = clock_timestamp()
                        WHERE room_shard_id = 'rooms-00'
                        """, logger: context.logger).collect()

                    let hostA2 = ActorHostIdentity(hostID: hostA1.hostID, incarnationID: UUID())
                    let shard0Successor = try await GatewaySingleRoomCoreAuthority.acquire(
                        url: context.url,
                        roomShardID: "rooms-00",
                        identity: hostA2,
                        eventLoop: context.eventLoop,
                        policy: context.policy,
                        leasePolicy: fastLease,
                        qualification: .standalone(),
                        logger: context.logger,
                        onAuthorityLost: {}
                    )
                    #expect(shard0Successor.epoch == 2)
                    // Verify rooms-01 was not evicted, killed, or disturbed at all!
                    #expect(qualB1.snapshot() != nil)
                    #expect(lostB1.withLock { $0 } == 0)
                    #expect(shard1.currentControlBackendPID == shard1OriginalPID)
                    try await shard0Successor.release()
                } catch {
                    try? await zombie0Conn.close()
                    throw error
                }
                try? await zombie0Conn.close()
                try await shard1.release()

                // Also verify a single Core process hosting BOTH rooms-00 and rooms-01 on the same DB.
                let multiShardHost = ActorHostIdentity(hostID: .init(uuid: UUID()), incarnationID: UUID())
                let hosted0Qual = try ActorServiceQualification(localNodeID: "core-multi")
                let hosted1Qual = try ActorServiceQualification(localNodeID: "core-multi")
                let hosted0 = try await GatewaySingleRoomCoreAuthority.acquire(
                    url: context.url,
                    roomShardID: "rooms-00",
                    identity: multiShardHost,
                    eventLoop: context.eventLoop,
                    policy: context.policy,
                    leasePolicy: fastLease,
                    qualification: hosted0Qual,
                    logger: context.logger,
                    onAuthorityLost: {}
                )
                let hosted0PID = try #require(hosted0.currentControlBackendPID)
                let hosted1 = try await GatewaySingleRoomCoreAuthority.acquire(
                    url: context.url,
                    roomShardID: "rooms-01",
                    identity: multiShardHost,
                    eventLoop: context.eventLoop,
                    policy: context.policy,
                    leasePolicy: fastLease,
                    qualification: hosted1Qual,
                    logger: context.logger,
                    onAuthorityLost: {}
                )
                #expect(hosted0.epoch == 3)
                #expect(hosted1.epoch == 2)
                #expect(hosted0.currentControlBackendPID == hosted0PID)
                try await hosted1.release()
                try await hosted0.release()
            } catch {
                try? await shard0.release()
                try? await shard1.release()
                throw error
            }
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
                        room_shard_id text PRIMARY KEY CONSTRAINT room_core_writer_shard_id_check CHECK (octet_length(btrim(room_shard_id)) BETWEEN 1 AND 128),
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
            } else {
                _ = try await inspector.query("DELETE FROM im.room_core_writer", logger: logger).collect()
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
