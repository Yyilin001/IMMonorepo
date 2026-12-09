import Foundation
import SQLKit

enum RoomOperationLedgerDomain: String, Sendable {
    case memberAdministration
    case membership
    case groupCapability
    case groupInvitation
    case messageModeration
}

enum AccountOperationLedgerDomain: String, Sendable {
    case accountPreference
    case social
    case directRoomOwner
}

enum PostgresOperationLedger {
    private struct PayloadRow: Decodable {
        let payload: String
    }

    static func insertRoomAdmission(
        domain: RoomOperationLedgerDomain,
        actorUserID: UUID,
        operationID: UUID,
        roomID: UUID,
        kind: String = "",
        payloadJSON: String,
        sql: any SQLDatabase
    ) async throws {
        try await sql.raw("""
            INSERT INTO im.room_operation_admissions(domain,actor_user_id,operation_id,room_id,kind,admission)
            VALUES(\(bind: domain.rawValue),\(bind: actorUserID),\(bind: operationID),\(bind: roomID),\(bind: kind),\(bind: payloadJSON)::jsonb)
            """).run()
    }

    static func loadRoomAdmissionJSON(
        domain: RoomOperationLedgerDomain,
        actorUserID: UUID,
        operationID: UUID,
        sql: any SQLDatabase
    ) async throws -> String? {
        try await sql.raw("""
            SELECT admission::text AS payload FROM im.room_operation_admissions
            WHERE domain=\(bind: domain.rawValue) AND actor_user_id=\(bind: actorUserID) AND operation_id=\(bind: operationID)
            """).first(decoding: PayloadRow.self)?.payload
    }

    static func insertRoomReceipt(
        domain: RoomOperationLedgerDomain,
        actorUserID: UUID,
        operationID: UUID,
        roomID: UUID,
        kind: String = "",
        payloadJSON: String,
        sql: any SQLDatabase
    ) async throws {
        try await sql.raw("""
            INSERT INTO im.room_operation_receipts(domain,actor_user_id,operation_id,room_id,kind,receipt)
            VALUES(\(bind: domain.rawValue),\(bind: actorUserID),\(bind: operationID),\(bind: roomID),\(bind: kind),\(bind: payloadJSON)::jsonb)
            """).run()
    }

    static func loadRoomReceiptJSON(
        domain: RoomOperationLedgerDomain,
        actorUserID: UUID,
        operationID: UUID,
        sql: any SQLDatabase
    ) async throws -> String? {
        try await sql.raw("""
            SELECT receipt::text AS payload FROM im.room_operation_receipts
            WHERE domain=\(bind: domain.rawValue) AND actor_user_id=\(bind: actorUserID) AND operation_id=\(bind: operationID)
            """).first(decoding: PayloadRow.self)?.payload
    }

    static func insertAccountReceipt(
        domain: AccountOperationLedgerDomain,
        actorUserID: UUID,
        operationID: UUID,
        kind: String = "",
        payloadJSON: String,
        sql: any SQLDatabase
    ) async throws {
        try await sql.raw("""
            INSERT INTO im.account_operation_receipts(domain,actor_user_id,operation_id,kind,receipt)
            VALUES(\(bind: domain.rawValue),\(bind: actorUserID),\(bind: operationID),\(bind: kind),\(bind: payloadJSON)::jsonb)
            """).run()
    }

    static func loadAccountReceiptJSON(
        domain: AccountOperationLedgerDomain,
        actorUserID: UUID,
        operationID: UUID,
        kind: String = "",
        sql: any SQLDatabase
    ) async throws -> String? {
        try await sql.raw("""
            SELECT receipt::text AS payload FROM im.account_operation_receipts
            WHERE domain=\(bind: domain.rawValue) AND actor_user_id=\(bind: actorUserID) AND operation_id=\(bind: operationID) AND kind=\(bind: kind)
            """).first(decoding: PayloadRow.self)?.payload
    }
}
