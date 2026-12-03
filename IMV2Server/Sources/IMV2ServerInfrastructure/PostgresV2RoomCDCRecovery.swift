import FluentKit
import Foundation
import IMV2ServerContracts
import SQLKit

/// Rebuilds a missing or invalid slot from a consistent snapshot. The room
/// bounds are staged in batches before the snapshot position becomes usable.
/// If any step is interrupted, the next attempt takes a new snapshot.
package struct PostgresV2RoomCDCRecovery: Sendable {
    private let database: any Database
    private let progress: PostgresV2RoomDispatchProgressStore

    /// Use a separate maintenance pool for the snapshot lease. Publishing
    /// each set of bounds uses the delivery pool held by the progress store.
    package init(database: any Database, progress: PostgresV2RoomDispatchProgressStore) {
        self.database = database
        self.progress = progress
    }

    package nonisolated(nonsending) func resumePoint(on connection: V2PgLogicalConnection) async throws -> UInt64 {
        let state = try await status()
        guard try await connection.sourceID(deadline: .now + .seconds(5)) == state.source_id else {
            throw V2RoomCDCRecoveryError.sourceMismatch
        }
        if state.slot_exists && !state.slot_matches { throw V2RoomCDCRecoveryError.slotMismatch }
        if state.slot_active { throw V2RoomCDCRecoveryError.slotBusy }
        if state.slot_usable,
           let snapshot = state.snapshot_lsn.flatMap(V2PgLogicalConnection.parseLSN),
           let confirmed = state.confirmed_lsn.flatMap(V2PgLogicalConnection.parseLSN), confirmed >= snapshot {
            return confirmed
        }

        try await updateSnapshotLSN(nil)
        if state.slot_exists { try await connection.dropSlot(deadline: .now + .seconds(10)) }
        let snapshot = try await connection.createSlot(deadline: .now + .seconds(30))
        try await publishSnapshotBounds(snapshot)
        try await updateSnapshotLSN(V2PgLogicalConnection.formatLSN(snapshot.startLSN))
        return snapshot.startLSN
    }

    private func status() async throws -> RoomCDCSlotStatus {
        try await v2WithBoundedPostgresStatement(database: database, deadline: .now + .seconds(5)) { sql in
            guard let state = try await sql.raw("""
                SELECT state.source_id,state.snapshot_lsn::text AS snapshot_lsn,
                       slot.confirmed_flush_lsn::text AS confirmed_lsn,
                       slot.slot_name IS NOT NULL AS slot_exists,
                       coalesce(slot.database=current_database() AND slot.plugin='pgoutput',false) AS slot_matches,
                       coalesce(slot.active,false) AS slot_active,
                       coalesce(slot.wal_status<>'lost',false) AS slot_usable
                FROM im_v2.room_dispatch_cdc_checkpoint state
                LEFT JOIN pg_catalog.pg_replication_slots slot
                  ON slot.slot_name=\(bind: V2PgLogicalConnection.slot)
                WHERE state.singleton
                """).first(decoding: RoomCDCSlotStatus.self) else {
                throw V2RoomDispatchError.corruptPersistence
            }
            return state
        }
    }

    private func updateSnapshotLSN(_ lsn: String?) async throws {
        try await v2WithBoundedPostgresStatement(database: database, deadline: .now + .seconds(5)) { sql in
            let changed = try await sql.raw("""
                UPDATE im_v2.room_dispatch_cdc_checkpoint
                SET snapshot_lsn=\(bind: lsn)::pg_lsn WHERE singleton RETURNING singleton
                """).first()
            guard changed != nil else { throw V2RoomDispatchError.corruptPersistence }
        }
    }

    private func publishSnapshotBounds(_ snapshot: V2RoomCDCSnapshot) async throws {
        try await v2WithRoomActivationTransaction(database: database, deadline: .now + .seconds(600),
                                                 importedSnapshot: snapshot.name) { db in
            guard let sql = db as? any SQLDatabase else { throw V2RoomDispatchError.corruptPersistence }
            var after: UUID?
            while true {
                try Task.checkCancellation()
                let rows = try await sql.raw("""
                    WITH rooms AS MATERIALIZED (
                        SELECT room_id FROM im_v2.rooms
                        WHERE \(bind: after)::uuid IS NULL OR room_id>\(bind: after)
                        ORDER BY room_id LIMIT 256
                    )
                    SELECT rooms.room_id, fact.room_sequence, fact.event_id
                    FROM rooms
                    LEFT JOIN im_v2.room_dispatch_progress p ON p.room_id=rooms.room_id
                    LEFT JOIN LATERAL im_v2.room_dispatch_head(rooms.room_id) fact
                      ON (fact.room_sequence,fact.event_id) > (
                          coalesce(p.pending_through,0), coalesce(p.pending_event_id,\(bind: V2RoomDispatchPosition.initial.eventID))
                      )
                    ORDER BY rooms.room_id
                    """).all(decoding: RoomCDCSnapshotBound.self)
                guard let last = rows.last else { break }
                var bounds: [UUID: V2RoomDispatchPosition] = [:]
                for row in rows {
                    if let sequence = row.room_sequence {
                        guard sequence > 0, let id = row.event_id else { throw V2RoomDispatchError.corruptPersistence }
                        bounds[row.room_id] = .init(sequence: UInt64(sequence), eventID: id)
                    }
                }
                try await progress.enqueue(upTo: bounds)
                after = last.room_id
            }
        }
    }
}

package enum V2RoomCDCRecoveryError: Error {
    case sourceMismatch
    case slotMismatch
    case slotBusy
}

private struct RoomCDCSlotStatus: Decodable, Sendable {
    let source_id: UUID
    let snapshot_lsn: String?
    let confirmed_lsn: String?
    let slot_exists: Bool
    let slot_matches: Bool
    let slot_active: Bool
    let slot_usable: Bool
}

private struct RoomCDCSnapshotBound: Decodable, Sendable {
    let room_id: UUID
    let room_sequence: Int64?
    let event_id: UUID?
}
