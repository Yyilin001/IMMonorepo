import IMServerContracts
import FluentKit
import Foundation
import IMCore
import IMRealtimeProtocol
import SQLKit

/// Room-owner facts, revision tombstones and immutable operation receipts share one transaction.
public struct PostgresConversationCapabilitiesStore: ConversationCapabilitiesStore {
    private let database: any Database
    private let activationScope: RoomActivationWriteScope?
    public init(database: any Database, activationScope: RoomActivationWriteScope? = nil) {
        self.database = database
        self.activationScope = activationScope
    }
    public func setConversationState(actorUserID: UserID, command: ConversationStateCommand, now: Date) async throws
        -> PersonalPreferenceReceipt
    {
        if let muteUntil = command.muteUntil, !postgresTimestampCanEncode(muteUntil) {
            throw ConversationCapabilitiesStoreError.invalidTimestamp
        }
        let identity = try command.identity(actorUserID: actorUserID)
        let fingerprint = try command.fingerprint(actorUserID: actorUserID)
        let receipt = try await submit(
            identity: identity, fingerprint: fingerprint, deadline: command.firstSubmissionDeadlineMilliseconds,
            expected: command.expectedRevision, now: now
        ) { sql, actor, room, current, time in
            guard current < Int64.max else { throw ConversationCapabilitiesStoreError.corruptPersistenceState }
            let revision = current + 1
            let pinned = command.isPinned ? time : nil
            let archived = command.isArchived ? time : nil
            try await sql.raw(
                "INSERT INTO im.user_room_preferences(user_id,room_id,pinned_at,archived_at,mute_until,updated_at,revision) VALUES(\(bind:actor),\(bind:room),\(bind:pinned),\(bind:archived),\(bind:command.muteUntil),\(bind:time),\(bind:revision)) ON CONFLICT(user_id,room_id) DO UPDATE SET pinned_at=EXCLUDED.pinned_at,archived_at=EXCLUDED.archived_at,mute_until=EXCLUDED.mute_until,updated_at=EXCLUDED.updated_at,revision=EXCLUDED.revision"
            ).run()
            guard let rawRevision = UInt64(exactly: revision),
                  let typedRevision = PersonalPreferenceRevision(rawValue: rawRevision)
            else { throw ConversationCapabilitiesStoreError.corruptPersistenceState }
            let value = ConversationState(
                roomID: command.roomID, isPinned: command.isPinned, isArchived: command.isArchived,
                muteUntil: command.muteUntil, updatedAt: time, revision: typedRevision)
            try await appendStateProjection(
                actor: actor, source: persistenceUUID(command.operationID, invalid: ConversationCapabilitiesStoreError.corruptPersistenceState), value: value, now: time, sql: sql)
            return .conversationState(value)
        }
        return receipt
    }
    private func submit(
        identity: OperationIdentity, fingerprint: OperationFingerprint, deadline: UInt64,
        expected: PersonalPreferenceRevision, now: Date,
        apply: @escaping @Sendable (any SQLDatabase, UUID, UUID, Int64, Date) async throws -> PersonalPreferenceValue
    ) async throws -> PersonalPreferenceReceipt {
        try await withPostgresTransactionRetry(
            database: database, maximumRetryCount: 0, classifyCommitFailure: activationScope != nil,
            useRoomDeadline: activationScope != nil
        ) { tx in
            guard let sql = tx as? any SQLDatabase else {
                throw ConversationCapabilitiesStoreError.corruptPersistenceState
            }
            let actor = try persistenceUUID(identity.accountID, invalid: ConversationCapabilitiesStoreError.corruptPersistenceState)
            let room = try roomUUID(identity)
            try await prepare(identity: identity, room: room, sql: sql)
            if let old = try await read(identity: identity, sql: sql) {
                guard old.fingerprint == fingerprint else {
                    throw ConversationCapabilitiesStoreError.operationPayloadMismatch
                }
                return old
            }
            // Lock the room before testing membership and the revision fence. Absent facts also serialize.
            var rejection: PersonalPreferenceRejection?
            do {
                try await assertActiveMember(actor: actor, room: room, sql: sql)
            } catch ConversationCapabilitiesStoreError.roomNotFound {
                rejection = .notFound
            } catch ConversationCapabilitiesStoreError.actorNotMember { rejection = .permissionDenied }
            guard
                let time = try await sql.raw("SELECT clock_timestamp() AS value").first(
                    decoding: PreferenceClockRow.self)?.value,
                let millis = Int64(exactly: (time.timeIntervalSince1970 * 1000).rounded(.towardZero)), millis >= 0
            else { throw ConversationCapabilitiesStoreError.corruptPersistenceState }
            if rejection == nil, UInt64(millis) > deadline { rejection = .expiredUnsubmitted }
            var current: Int64 = 0
            if rejection == nil {
                current =
                    try await sql.raw(
                        "SELECT revision AS value FROM im.user_room_preferences WHERE user_id=\(bind:actor) AND room_id=\(bind:room) FOR UPDATE"
                    ).first(decoding: PreferenceRevisionRow.self)?.value ?? 0
                if current != expected.signedValue || current == Int64.max {
                    guard let rawCurrent = UInt64(exactly: current),
                          let typedCurrent = PersonalPreferenceRevision(rawValue: rawCurrent)
                    else { throw ConversationCapabilitiesStoreError.corruptPersistenceState }
                    rejection = .revisionConflict(current: typedCurrent)
                }
            }
            let outcome: PersonalPreferenceTerminalOutcome
            if let rejection {
                outcome = .rejected(rejection)
            } else {
                outcome = .committed(try await apply(sql, actor, room, current, time))
            }
            return try await record(
                identity: identity, fingerprint: fingerprint, outcome: outcome, time: time, sql: sql)
        }
    }
    public func recover(actorUserID: UserID, request: PersonalPreferenceRecoveryRequest, now: Date) async throws
        -> PersonalPreferenceRecoveryResult
    {
        guard request.identity.accountID == actorUserID else {
            throw ConversationCapabilitiesStoreError.actorNotMember
        }
        return try await withPostgresTransactionRetry(
            database: database, maximumRetryCount: 0, classifyCommitFailure: activationScope != nil,
            useRoomDeadline: activationScope != nil
        ) { tx in
            guard let sql = tx as? any SQLDatabase else {
                throw ConversationCapabilitiesStoreError.corruptPersistenceState
            }
            try await prepare(identity: request.identity, room: persistenceUUID(request.roomID, invalid: ConversationCapabilitiesStoreError.corruptPersistenceState), sql: sql)
            if let receipt = try await read(identity: request.identity, sql: sql) {
                return receipt.fingerprint == request.fingerprint ? .receipt(receipt) : .fingerprintConflict
            }
            guard request.action == .closeIfAbsent else { return .unresolved }
            guard
                let time = try await sql.raw("SELECT clock_timestamp() AS value").first(
                    decoding: PreferenceClockRow.self)?.value
            else { throw ConversationCapabilitiesStoreError.corruptPersistenceState }
            return .receipt(
                try await record(
                    identity: request.identity, fingerprint: request.fingerprint, outcome: .closed, time: time, sql: sql
                ))
        }
    }
    private func prepare(identity: OperationIdentity, room: UUID, sql: any SQLDatabase) async throws {
        if activationScope != nil { try await setRoomActivationSQLTimeouts(.default, sql: sql) }
        try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind:identity.storageKey),0))").run()
        if let activationScope { try await activationScope.require([room], sql: sql) }
    }
    private func read(identity: OperationIdentity, sql: any SQLDatabase) async throws -> PersonalPreferenceReceipt?
    {
        guard
            let row = try await sql.raw(
                "SELECT receipt::text AS value,fingerprint_version,request_fingerprint,kind,actor_user_id,operation_id,scope_id AS room_id,outcome_kind FROM im.profile_operation_receipts WHERE domain='personalPreference' AND identity_key=\(bind:identity.storageKey)"
            ).first(decoding: PreferenceReceiptRow.self)
        else { return nil }
        let receipt = try ServerJSON.decode(PersonalPreferenceReceipt.self, from: Data(row.value.utf8))
        let expectedOutcome: String
        switch receipt.outcome {
        case .committed: expectedOutcome = "committed"
        case .rejected: expectedOutcome = "rejected"
        case .closed: expectedOutcome = "closed"
        }
        guard row.outcomeKind == expectedOutcome, receipt.identity == identity,
            Int16(exactly: receipt.fingerprint.version) == row.fingerprintVersion,
            receipt.fingerprint.digest == row.requestFingerprint,
            row.kind == identity.kind.rawValue, row.actorUserID == identity.accountID.uuidValue,
            row.operationID.uuidString.lowercased() == identity.operation.rawOperationID.lowercased(),
            row.roomID == (try roomUUID(identity))
        else { throw ConversationCapabilitiesStoreError.corruptPersistenceState }
        return receipt
    }
    private func record(
        identity: OperationIdentity, fingerprint: OperationFingerprint,
        outcome: PersonalPreferenceTerminalOutcome, time: Date, sql: any SQLDatabase
    ) async throws -> PersonalPreferenceReceipt {
        guard let operationUUID = UUID(uuidString: identity.operation.rawOperationID),
            let millis = UInt64(exactly: (time.timeIntervalSince1970 * 1000).rounded(.towardZero))
        else { throw ConversationCapabilitiesStoreError.corruptPersistenceState }
        let receipt = try PersonalPreferenceReceipt(
            identity: identity, fingerprint: fingerprint, outcome: outcome, resolvedAtMilliseconds: millis)
        let json = String(decoding: try ServerJSON.encode(receipt), as: UTF8.self)
        let outcomeKind: String
        switch outcome {
        case .committed: outcomeKind = "committed"
        case .rejected: outcomeKind = "rejected"
        case .closed: outcomeKind = "closed"
        }
        try await sql.raw(
            "INSERT INTO im.profile_operation_receipts(domain,identity_key,actor_user_id,operation_id,scope_id,kind,fingerprint_version,request_fingerprint,outcome_kind,receipt,created_at) VALUES('personalPreference',\(bind:identity.storageKey),\(bind:persistenceUUID(identity.accountID, invalid: ConversationCapabilitiesStoreError.corruptPersistenceState)),\(bind:operationUUID),\(bind:roomUUID(identity)),\(bind:identity.kind.rawValue),\(bind:Int16(fingerprint.version)),\(bind:fingerprint.digest),\(bind:outcomeKind),\(bind:json)::jsonb,\(bind:time))"
        ).run()
        return receipt
    }
    private func roomUUID(_ identity: OperationIdentity) throws -> UUID {
        switch identity.scope {
        case .room(let room): return try persistenceUUID(room, invalid: ConversationCapabilitiesStoreError.corruptPersistenceState)
        default: throw ConversationCapabilitiesStoreError.corruptPersistenceState
        }
    }
    private func assertActiveMember(actor: UUID, room: UUID, sql: any SQLDatabase) async throws {
        guard
            let revision = try await sql.raw(
                "SELECT membership_revision FROM im.rooms WHERE room_id = \(bind: room) FOR UPDATE"
            ).first(decoding: CapabilityRoomRow.self)?.membershipRevision
        else { throw ConversationCapabilitiesStoreError.roomNotFound }
        let member =
            try await sql.raw(
                "SELECT EXISTS (SELECT 1 FROM im.room_memberships WHERE room_id = \(bind: room) AND user_id = \(bind: actor) AND joined_revision <= \(bind: revision) AND (left_revision IS NULL OR left_revision > \(bind: revision))) AS value"
            ).first(decoding: CapabilityBooleanRow.self)?.value ?? false
        guard member else { throw ConversationCapabilitiesStoreError.actorNotMember }
    }
    // 向存储绑定原始时钟值；响应日期解码后若重新编码，可能再损失一微秒。
    // 载荷时间戳使用已提交值。
    private func appendStateProjection(
        actor: UUID, source: UUID, value: ConversationState, now: Date, sql: any SQLDatabase
    ) async throws {
        let roomUUID = try persistenceUUID(value.roomID, invalid: ConversationCapabilitiesStoreError.corruptPersistenceState)
        let muteUntilMs: Int64
        if let muteUntil = value.muteUntil {
            guard let ms = Int64(exactly: (muteUntil.timeIntervalSince1970 * 1_000).rounded(.towardZero)) else {
                throw ConversationCapabilitiesStoreError.invalidTimestamp
            }
            muteUntilMs = ms
        } else {
            muteUntilMs = 0
        }
        guard let updatedAtMs = Int64(exactly: (value.updatedAt.timeIntervalSince1970 * 1_000).rounded(.towardZero)) else {
            throw ConversationCapabilitiesStoreError.corruptPersistenceState
        }
        var item = IMPersonalConversationStatePayload()
        item.roomID = roomUUID.wireBytes
        item.isPinned = value.isPinned
        item.isArchived = value.isArchived
        item.muteUntilMs = muteUntilMs
        item.revision = value.revision.rawValue
        item.updatedAtMs = updatedAtMs
        var wire = IMPersonalSyncPayload()
        wire.conversationState = item
        let payloadData = try wire.serializedDeterministicData()
        try await sql.raw(
            "INSERT INTO im.user_state_event_outbox (user_id, source_event_id, projection_kind, payload, created_at, next_attempt_at, source_room_id) VALUES (\(bind: actor), \(bind: source), 'conversation_state', \(bind: payloadData), \(bind: now), \(bind: now), \(bind: roomUUID))"
        ).run()
    }

}
private struct PreferenceReceiptRow: Decodable {
    let value: String
    let fingerprintVersion: Int16
    let requestFingerprint: Data
    let kind: String
    let actorUserID: UUID
    let operationID: UUID
    let roomID: UUID
    let outcomeKind: String
    enum CodingKeys: String, CodingKey {
        case value, kind
        case fingerprintVersion = "fingerprint_version"
        case requestFingerprint = "request_fingerprint"
        case actorUserID = "actor_user_id"
        case operationID = "operation_id"
        case roomID = "room_id"
        case outcomeKind = "outcome_kind"
    }
}
private struct PreferenceClockRow: Decodable { let value: Date }
private struct PreferenceRevisionRow: Decodable { let value: Int64 }
private struct CapabilityRoomRow: Decodable {
    let membershipRevision: Int64
    enum CodingKeys: String, CodingKey { case membershipRevision = "membership_revision" }
}
private struct CapabilityBooleanRow: Decodable { let value: Bool }
