import Foundation
import IMCore
import IMRealtimeProtocol
import IMServerContracts
import SQLKit

/// 在权威控制偏好锁下解析房间读取或控制策略候选项。
/// 调用方保持此事务存活，直至目标提交。
func resolveDirectReadReceiptCandidate(
    _ event: UserStateEvent, sql: any SQLDatabase, schema: String
) async throws -> Data {
    guard schema.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil,
          event.kind == .directReadReceipt,
          let wire = try? event.decodedPayload(),
          case .directReadReceiptCandidate(let candidate)? = wire.kind,
          let roomID = try? UUID(wireBytes: candidate.roomID),
          let readerUserID = try? UUID(wireBytes: candidate.readerUserID),
          let viewer = event.userID.uuidValue,
          readerUserID != viewer,
          Int64(exactly: candidate.readThroughRoomSequence) != nil else {
        throw UserStateEventError.invalidEvent
    }
    let users = [readerUserID, viewer].sorted { $0.uuidString < $1.uuidString }
    for user in users {
        let key = "read-receipt-preference:" + user.uuidString
        try await sql.raw("SELECT pg_advisory_xact_lock_shared(hashtextextended(\(bind: key), 0))").run()
    }
    let rows = try await sql.raw("""
        SELECT user_id, allows_direct_read_receipts, preference_revision
        FROM \(unsafeRaw: schema).user_read_receipt_preferences
        WHERE user_id IN (\(bind: readerUserID), \(bind: viewer))
        """).all(decoding: DirectReadPolicyRow.self)
    guard rows.allSatisfy({ $0.revision > 0 }) else {
        throw UserStateEventError.corruptPersistenceState
    }
    let readerPolicy = rows.first { $0.userID == readerUserID }
    let viewerPolicy = rows.first { $0.userID == viewer }
    let visible = (readerPolicy?.allowsDirect ?? true) && (viewerPolicy?.allowsDirect ?? true)
    var resolved = IMPersonalDirectReadReceiptPayload()
    resolved.roomID = roomID.wireBytes
    resolved.readerUserID = readerUserID.wireBytes
    resolved.readThroughRoomSequence = visible ? candidate.readThroughRoomSequence : 0
    resolved.recordedAtMs = candidate.recordedAtMs
    resolved.isVisible = visible
    resolved.readerPreferenceRevision = UInt64(readerPolicy?.revision ?? 0)
    resolved.viewerPreferenceRevision = UInt64(viewerPolicy?.revision ?? 0)
    var syncPayload = IMPersonalSyncPayload()
    syncPayload.directReadReceipt = resolved
    return try syncPayload.serializedDeterministicData()
}

private struct DirectReadPolicyRow: Decodable {
    let userID: UUID
    let allowsDirect: Bool
    let revision: Int64
    enum CodingKeys: String, CodingKey {
        case userID = "user_id", allowsDirect = "allows_direct_read_receipts"
        case revision = "preference_revision"
    }
}
