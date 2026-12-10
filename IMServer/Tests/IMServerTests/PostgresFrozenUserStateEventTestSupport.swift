@testable import IMServerContracts
import Foundation
import IMCore
import IMRealtimeProtocol
import SQLKit
import SwiftProtobuf

/// Reads immutable producer facts for projector disorder tests. Leasing itself
/// deliberately serializes a user's stream, so it cannot supply both A and B.
func frozenUserStateEvents(
    on sql: any SQLDatabase, userID: UUID, kind: UserStateEventKind
) async throws -> [UserStateEvent] {
    let rows = try await sql.raw("""
        SELECT source_event_id, user_id, payload, created_at
        FROM im.user_state_event_outbox
        WHERE user_id = \(bind: userID) AND projection_kind = \(bind: kind.rawValue)
        ORDER BY source_event_id
        """).all(decoding: FrozenUserStateEventRow.self)
    let decoded = try rows.map { row -> (revision: UInt64, row: FrozenUserStateEventRow) in
        let wire = try IMPersonalSyncPayload(serializedBytes: row.payload)
        return (frozenUserStateEventRevision(wire), row)
    }
    let sorted = decoded.sorted { lhs, rhs in
        if lhs.revision != rhs.revision { return lhs.revision > rhs.revision }
        return lhs.row.sourceEventID.uuidString.lowercased() < rhs.row.sourceEventID.uuidString.lowercased()
    }
    return try sorted.map { _, row in
        try .init(sourceEventID: .init(uuid: row.sourceEventID), userID: .init(uuid: row.userID),
                  kind: kind, payload: row.payload, createdAt: row.createdAt)
    }
}

private func frozenUserStateEventRevision(_ payload: IMPersonalSyncPayload) -> UInt64 {
    switch payload.kind {
    case .contactAlias(let v): v.revision
    case .conversationState(let v): v.revision
    case .strangerMessagePermission(let v): v.revision
    case .userAddPermission(let v): v.revision
    case .liveActivityPreferences(let v): v.revision
    case .readReceiptPreferences(let v): v.preferenceRevision
    case .directRoomProfile(let v): v.revision
    case .directSendingCapability(let v): v.stateVersion
    case .profileInvalidation(let v): v.minimumProfileRevision
    case .groupCreated(let v): v.membershipRevision
    case .membershipChanged(let v): v.membershipRevision
    case .ownershipTransferred(let v): v.membershipRevision
    case .groupDissolved(let v): v.membershipRevision
    case .roomHead(let v): v.roomSequence
    case .directReadReceipt(let v): v.readThroughRoomSequence
    case .directReadReceiptCandidate(let v): v.readThroughRoomSequence
    case .ownReadWatermark(let v): v.readThroughRoomSequence
    case .timelineActivity(let v): v.timelineSequence
    case .favoriteSnapshot(let v): v.hasSnapshot ? v.snapshot.sourceRevision : 0
    case .relationship(let v): UInt64(max(0, v.updatedAtMs))
    case .userBlock(let v): UInt64(max(0, v.updatedAtMs))
    case nil: 0
    }
}

private struct FrozenUserStateEventRow: Decodable {
    let sourceEventID: UUID
    let userID: UUID
    let payload: Data
    let createdAt: PersistenceTimestamp
    enum CodingKeys: String, CodingKey {
        case sourceEventID = "source_event_id", userID = "user_id"
        case payload, createdAt = "created_at"
    }
}
