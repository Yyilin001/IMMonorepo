import FluentKit
import Foundation
import IMServerContracts
import SQLKit
import Synchronization

/// The Core supervises one streaming task and a separate group-page task.
/// Each stream attempt owns its connection and drops it before a retry.
package struct PostgresRoomCDCWorker: Sendable {
    private let databaseURL: String
    private let maintenanceDatabase: any Database
    private let recovery: PostgresRoomCDCRecovery
    private let delivery: PostgresRoomCDCDelivery
    private let projectionObservation = RoomCDCProjectionObservation()
    private let heartbeatState = RoomCDCHeartbeatState()

    package init(
        databaseURL: String,
        maintenanceDatabase: any Database,
        deliveryDatabase: any Database,
        concurrentWriters: Int = 1,
        routedProjector: (@Sendable ([RoomDispatchFactTarget]) async throws -> [UserSyncWake])? = nil
    ) throws {
        self.databaseURL = databaseURL
        self.maintenanceDatabase = maintenanceDatabase
        let progress = PostgresRoomDispatchProgressStore(database: deliveryDatabase)
        recovery = .init(database: maintenanceDatabase, progress: progress)
        let accountDatabase = (deliveryDatabase as? EventLoopBalancedDatabase)?.usingObservationSource(.userStateProjection)
            ?? deliveryDatabase
        delivery = try .init(database: accountDatabase, concurrentWriters: concurrentWriters, routedProjector: routedProjector)
    }

    package func runStream() async throws {
        let connection = try await PgLogicalConnection.connect(databaseURL: databaseURL, deadline: .now + .seconds(5))
        let position = try await recovery.resumePoint(on: connection)
        try await connection.startStreaming(from: position, deadline: .now + .seconds(5))
        heartbeatState.beginNewSession()
        try await connection.consumeCommittedRoomFacts(startingAt: position, concurrentWriters: delivery.concurrentWriters) { facts in
            let started = ContinuousClock.now
            projectionObservation.begin(facts: facts.count)
            var durable = false
            defer {
                projectionObservation.finish(facts: facts.count, elapsed: started.duration(to: .now), durable: durable)
            }
            try await DatabaseLoanObservationContext.$source.withValue(.roomCDCProjection) {
                try await delivery.persist(facts)
            }
            durable = true
        }
    }

    package func projectionPrometheus() -> String { projectionObservation.prometheus() }

    package static func combinedProjectionPrometheus(_ workers: [PostgresRoomCDCWorker]) -> String {
        guard !workers.isEmpty else { return "" }
        if workers.count == 1 { return workers[0].projectionPrometheus() }
        var totalInFlight = 0
        var maxBatch = 0
        var totalCompleted: UInt64 = 0
        var totalFailed: UInt64 = 0
        var totalDurable: UInt64 = 0
        var totalSeconds = 0.0
        for worker in workers {
            let state = worker.projectionObservation.snapshot()
            totalInFlight += state.inFlightFacts
            maxBatch = max(maxBatch, state.largestBatch)
            totalCompleted &+= state.completed
            totalFailed &+= state.failed
            totalDurable &+= state.durableFacts
            totalSeconds += state.seconds
        }
        return RoomCDCProjectionObservation.renderPrometheus(
            inFlightFacts: totalInFlight,
            largestBatch: maxBatch,
            completed: totalCompleted,
            failed: totalFailed,
            durableFacts: totalDurable,
            seconds: totalSeconds
        )
    }

    package func verify() async throws {
        let source = try await withBoundedPostgresStatement(database: maintenanceDatabase, deadline: .now + .seconds(5)) { sql in
            try await sql.raw("""
                SELECT state.source_id
                FROM im.room_dispatch_cdc_checkpoint state
                WHERE state.singleton AND current_setting('wal_level')='logical' AND NOT pg_is_in_recovery()
                  AND EXISTS (SELECT 1 FROM pg_publication p WHERE p.pubname=\(bind: PgLogicalConnection.publication)
                      AND p.pubinsert AND NOT (p.puballtables OR p.pubupdate OR p.pubdelete OR p.pubtruncate))
                  AND (SELECT count(*) FROM pg_publication_tables t
                       WHERE t.pubname=\(bind: PgLogicalConnection.publication))=2
                  AND EXISTS (SELECT 1 FROM pg_publication_tables t
                      WHERE t.pubname=\(bind: PgLogicalConnection.publication) AND t.schemaname='im'
                        AND t.tablename='message_send_completions' AND t.rowfilter='(rejection_code IS NULL)'
                        AND t.attnames @> ARRAY['event_id','room_id','room_sequence','message_id',
                            'accepted_membership_revision','sender_user_id','direct_recipient_user_id',
                            'group_capacity_class','dispatch_mentioned_user_ids','dispatch_mentions_everyone','created_at']::name[]
                        AND cardinality(t.attnames)=11)
                  AND EXISTS (SELECT 1 FROM pg_publication_tables t
                      WHERE t.pubname=\(bind: PgLogicalConnection.publication) AND t.schemaname='im'
                        AND t.tablename='room_events' AND t.rowfilter='(event_type <> ''message.accepted''::text)'
                        AND t.attnames @> ARRAY['event_id','room_id','room_sequence',
                            'committed_membership_revision','actor_user_id','created_at']::name[]
                        AND cardinality(t.attnames)=6)
                """).first(decoding: RoomCDCSource.self)
        }
        guard let source else { throw SchemaReadinessError.unavailableTable("im_room_dispatch[publication]") }
        let connection = try await PgLogicalConnection.connect(databaseURL: databaseURL, deadline: .now + .seconds(5))
        guard try await connection.sourceID(deadline: .now + .seconds(5)) == source.source_id else {
            throw RoomCDCRecoveryError.sourceMismatch
        }
    }

    package func drainPendingPages(after room: UUID?) async throws -> (lastRoom: UUID?, completed: Int, failed: Int) {
        try await DatabaseLoanObservationContext.$source.withValue(.roomCDCPaging) {
            try await delivery.drainPendingPages(after: room)
        }
    }

    package func discoverLargeRooms(after room: UUID?) async throws -> (lastRoom: UUID?, scheduled: Int) {
        try await delivery.discoverLargeRooms(after: room)
    }

    package func emitHeartbeat() async throws {
        try await withBoundedPostgresStatement(database: maintenanceDatabase, deadline: .now + .seconds(5)) { sql in
            guard let current = try await sql.raw("SELECT pg_catalog.pg_current_wal_lsn()::text AS lsn")
                .first(decoding: RoomCDCWalLSN.self),
                let generation = heartbeatState.generationIfEmitNeeded(currentLSN: current.lsn)
            else {
                return
            }
            try await sql.raw("SELECT pg_catalog.pg_logical_emit_message(true, 'im_room_dispatch_heartbeat', '')").run()
            if let settled = try await sql.raw("SELECT pg_catalog.pg_current_wal_lsn()::text AS lsn")
                .first(decoding: RoomCDCWalLSN.self) {
                heartbeatState.recordSettled(lsn: settled.lsn, generation: generation)
            }
        }
    }
}

private struct RoomCDCSource: Decodable, Sendable { let source_id: UUID }
private struct RoomCDCWalLSN: Decodable, Sendable { let lsn: String }

private final class RoomCDCHeartbeatState: Sendable {
    private struct State: Sendable {
        var sessionGeneration: UInt64 = 0
        var lastSettledLSN: String?
    }
    private let state = Mutex(State())

    func beginNewSession() {
        state.withLock { state in
            state.sessionGeneration &+= 1
            state.lastSettledLSN = nil
        }
    }

    func generationIfEmitNeeded(currentLSN: String) -> UInt64? {
        state.withLock { state in
            if state.lastSettledLSN == currentLSN {
                return nil
            }
            return state.sessionGeneration
        }
    }

    func recordSettled(lsn: String, generation: UInt64) {
        state.withLock { state in
            guard state.sessionGeneration == generation else { return }
            state.lastSettledLSN = lsn
        }
    }
}

private final class RoomCDCProjectionObservation: Sendable {
    struct Counters: Sendable {
        var inFlightFacts = 0
        var largestBatch = 0
        var completed: UInt64 = 0
        var failed: UInt64 = 0
        var durableFacts: UInt64 = 0
        var seconds = 0.0
    }
    private let counters = Mutex(Counters())

    func begin(facts: Int) {
        counters.withLock { state in
            state.inFlightFacts += facts
            state.largestBatch = max(state.largestBatch, facts)
        }
    }

    func finish(facts: Int, elapsed: Duration, durable: Bool) {
        let parts = elapsed.components
        counters.withLock { state in
            state.inFlightFacts -= facts
            state.seconds += Double(parts.seconds) + Double(parts.attoseconds) / 1e18
            if durable {
                state.completed &+= 1
                state.durableFacts &+= UInt64(facts)
            } else {
                state.failed &+= 1
            }
        }
    }

    func snapshot() -> Counters { counters.withLock { $0 } }

    func prometheus() -> String {
        let state = counters.withLock { $0 }
        return Self.renderPrometheus(
            inFlightFacts: state.inFlightFacts,
            largestBatch: state.largestBatch,
            completed: state.completed,
            failed: state.failed,
            durableFacts: state.durableFacts,
            seconds: state.seconds
        )
    }

    static func renderPrometheus(
        inFlightFacts: Int,
        largestBatch: Int,
        completed: UInt64,
        failed: UInt64,
        durableFacts: UInt64,
        seconds: Double
    ) -> String {
        return """
        # TYPE im_room_cdc_projection_batches_total counter
        im_room_cdc_projection_batches_total{result="durable"} \(completed)
        im_room_cdc_projection_batches_total{result="failed"} \(failed)
        # HELP im_room_cdc_projection_durable_facts_total Facts projected or retained for paging, including replay.
        # TYPE im_room_cdc_projection_durable_facts_total counter
        im_room_cdc_projection_durable_facts_total \(durableFacts)
        # HELP im_room_cdc_projection_seconds_total Time in persistence, including database acquisition.
        # TYPE im_room_cdc_projection_seconds_total counter
        im_room_cdc_projection_seconds_total \(seconds)
        # TYPE im_room_cdc_projection_in_flight_facts gauge
        im_room_cdc_projection_in_flight_facts \(inFlightFacts)
        # TYPE im_room_cdc_projection_largest_batch gauge
        im_room_cdc_projection_largest_batch \(largestBatch)
        """ + "\n"
    }
}
