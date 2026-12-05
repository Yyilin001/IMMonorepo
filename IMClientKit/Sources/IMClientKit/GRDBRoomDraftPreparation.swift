import Foundation
import GRDB

/// Only these local tables share the confirmation and preparation state machine.
enum RoomDraftTable: String {
    case membership = "membership_intents"
    case memberAdministration = "member_administration_intents"
    case groupCapability = "group_capability_intents"
    case invitation = "invitation_operation_intents"
}

extension GRDBLocalSyncStore {
    func beginRoomDraftPreparation<Pending>(in table: RoomDraftTable, now: Date,
        decode: (Row, Database) throws -> Pending, confirmedUntil: (Pending) -> UInt64) throws -> Pending? {
        let time = try Self.commandRetryTimestamp(now)
        return try databasePool.write { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT * FROM \(table.rawValue) WHERE preparation_state='ready' AND preparation_next_at<=?
                ORDER BY local_sequence LIMIT 1
                """, arguments: [time]) else { return nil }
            let confirmationEnd = Double(confirmedUntil(try decode(row, db))) / 1_000
            let id: String = row["intent_id"], attempts: Int = row["preparation_attempts"]
            let deadline: Double? = row["preparation_deadline"]
            guard attempts < 5, deadline.map({ $0 > time }) ?? true, confirmationEnd > time else {
                try db.execute(sql: """
                    UPDATE \(table.rawValue) SET preparation_state='paused',last_preparation_code='CONFIRMATION_REQUIRED'
                    WHERE intent_id=?
                    """, arguments: [id])
                return nil
            }
            let end = min(deadline ?? time + 60, confirmationEnd)
            try db.execute(sql: """
                UPDATE \(table.rawValue) SET preparation_attempts=preparation_attempts+1,preparation_deadline=?
                WHERE intent_id=?
                """, arguments: [end, id])
            guard let updated = try Row.fetchOne(db, sql: "SELECT * FROM \(table.rawValue) WHERE intent_id=?", arguments: [id]) else {
                throw OperationWorkError.invalidRecord
            }
            return try decode(updated, db)
        }
    }

    func pauseRoomDraftPreparation(_ table: RoomDraftTable, id: UUID, until: Date = Date(), code: String, paused: Bool = true) throws {
        let time = try Self.commandRetryTimestamp(until)
        try databasePool.write { db in
            try db.execute(sql: """
                UPDATE \(table.rawValue) SET preparation_state=?,preparation_next_at=MAX(preparation_next_at,?),last_preparation_code=?
                WHERE intent_id=? AND preparation_state='ready' AND work_id IS NULL
                """, arguments: [paused ? "paused" : "ready", time, code, id.uuidString])
        }
    }

    func roomDraftPreparationSchedule(_ table: RoomDraftTable) -> CommandRetrySchedule {
        let query = "SELECT MIN(preparation_next_at) FROM \(table.rawValue) WHERE preparation_state='ready'"
        return databasePool.retrySchedule { try Double.fetchOne($0, sql: query) }
    }
}
