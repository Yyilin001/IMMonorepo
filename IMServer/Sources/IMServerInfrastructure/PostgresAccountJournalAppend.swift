import FluentKit
import Foundation
import IMCore
import IMRealtimeProtocol
import IMServerContracts
import NIOCore
import PostgresNIO
import SQLKit

extension PostgresUserStateEventProjector {
    static let maximumRoomFactProjections = 1024

    /// Batch already accepted room facts on one account storage shard. Sequence
    /// rows serialize writers only. Snapshot checkpoints never participate.
    package func appendRoomFacts(_ targets: [RoomDispatchFactTarget],
                                 includeSyncLog: Bool = true,
                                 deadline: ContinuousClock.Instant = .now + .seconds(10)) async throws {
        let wakes = try await appendRoomFactsReturningWakes(targets, includeSyncLog: includeSyncLog, deadline: deadline)
        await wakePublisher.notifyCommitted(wakes)
    }

    package func appendRoomFactsReturningWakes(_ targets: [RoomDispatchFactTarget],
                                               includeSyncLog: Bool = true,
                                               deadline: ContinuousClock.Instant = .now + .seconds(10)) async throws -> [UserSyncWake] {
        try await withRoomActivationTransaction(database: database, deadline: deadline) { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw RoomDispatchError.corruptPersistence }
            return try await appendRoomFacts(targets, includeSyncLog: includeSyncLog, in: sql)
        }
    }

    @discardableResult
    func appendRoomFacts(_ targets: [RoomDispatchFactTarget],
                         includeSyncLog: Bool = true,
                         in sql: any SQLDatabase) async throws -> [UserSyncWake] {
        let maximumRows = Self.maximumRoomFactProjections
        guard !targets.isEmpty, targets.count <= maximumRows,
              targets.allSatisfy({ (1...maximumRows).contains($0.facts.count) }) else {
            throw RoomDispatchError.invalidInput
        }
        let rowCount = targets.reduce(0) { $0 + $1.facts.count }
        guard rowCount <= maximumRows else { throw RoomDispatchError.invalidInput }
        var rowUserIDs: [UUID] = []
        var rowSourceEventIDs: [UUID] = []
        var rowCreatedAtMicroseconds: [Int64] = []
        var rowMessageIDs: [UUID?] = []
        var rowRoomIDs: [UUID] = []
        var rowRoomSequences: [Int64] = []
        var rowMembershipRevisions: [Int64] = []
        var rowSenderUserIDs: [UUID?] = []
        var rowIsMentions: [Bool] = []
        var rowRequiresNotifications: [Bool] = []
        var rowPayloads: [Data] = []
        rowUserIDs.reserveCapacity(rowCount)
        rowSourceEventIDs.reserveCapacity(rowCount)
        rowCreatedAtMicroseconds.reserveCapacity(rowCount)
        rowMessageIDs.reserveCapacity(rowCount)
        rowRoomIDs.reserveCapacity(rowCount)
        rowRoomSequences.reserveCapacity(rowCount)
        rowMembershipRevisions.reserveCapacity(rowCount)
        rowSenderUserIDs.reserveCapacity(rowCount)
        rowIsMentions.reserveCapacity(rowCount)
        rowRequiresNotifications.reserveCapacity(rowCount)
        rowPayloads.reserveCapacity(rowCount)

        var notifyUserIDs: [UUID] = []
        var notifySourceEventIDs: [UUID] = []
        var notifyCreatedAtMicroseconds: [Int64] = []
        var notifyMessageIDs: [UUID] = []
        var notifyRoomIDs: [UUID] = []
        var notifyRoomSequences: [Int64] = []
        var notifyMembershipRevisions: [Int64] = []
        var notifySenderUserIDs: [UUID] = []
        var notifyIsMentions: [Bool] = []

        var syncUsersSet = Set<UUID>(minimumCapacity: targets.count)
        var seenUsers = Set<UUID>(minimumCapacity: targets.count)
        var payloadCache: [RoomHeadPayloadCacheKey: Data] = [:]
        for target in targets {
            guard let user = target.userID.uuidValue, seenUsers.insert(user).inserted else {
                throw RoomDispatchError.invalidInput
            }
            var seenEvents = Set<UUID>(minimumCapacity: target.facts.count)
            for fact in target.facts {
                let sender = fact.senderID?.uuidValue
                guard let room = fact.roomID.uuidValue,
                      let sequence = Int64(exactly: fact.roomSequence), sequence > 0,
                      let revision = Int64(exactly: fact.membershipRevision),
                      fact.messageID == nil || sender != nil,
                      seenEvents.insert(fact.eventID).inserted else { throw RoomDispatchError.invalidInput }
                let isMention = fact.mentionsEveryone || fact.mentionedUserIDs.contains(target.userID)
                let shouldWriteSyncLog = includeSyncLog && fact.requiresSyncLog(for: target.userID)
                let shouldWriteNotification = fact.requiresNotification(for: target.userID)
                if shouldWriteSyncLog {
                    syncUsersSet.insert(user)
                    let cacheKey = RoomHeadPayloadCacheKey(
                        roomID: room,
                        roomSequence: fact.roomSequence,
                        membershipRevision: fact.membershipRevision,
                        messageID: fact.messageID,
                        senderUserID: sender,
                        isMention: isMention
                    )
                    let payload: Data
                    if let cached = payloadCache[cacheKey] {
                        payload = cached
                    } else {
                        let wire = makePersonalRoomHeadPayload(
                            roomID: room,
                            roomSequence: fact.roomSequence,
                            membershipRevision: fact.membershipRevision,
                            messageID: fact.messageID,
                            senderUserID: sender,
                            isMention: isMention
                        )
                        guard let serialized = try? wire.serializedDeterministicData(), !serialized.isEmpty else {
                            throw RoomDispatchError.invalidInput
                        }
                        payloadCache[cacheKey] = serialized
                        payload = serialized
                    }
                    rowUserIDs.append(user)
                    rowSourceEventIDs.append(fact.eventID)
                    rowCreatedAtMicroseconds.append(fact.createdAtTimestamp.microseconds)
                    rowMessageIDs.append(fact.messageID)
                    rowRoomIDs.append(room)
                    rowRoomSequences.append(sequence)
                    rowMembershipRevisions.append(revision)
                    rowSenderUserIDs.append(sender)
                    rowIsMentions.append(isMention)
                    rowRequiresNotifications.append(shouldWriteNotification)
                    rowPayloads.append(payload)
                } else if shouldWriteNotification {
                    guard let messageID = fact.messageID, let sender else {
                        throw RoomDispatchError.invalidInput
                    }
                    notifyUserIDs.append(user)
                    notifySourceEventIDs.append(fact.eventID)
                    notifyCreatedAtMicroseconds.append(fact.createdAtTimestamp.microseconds)
                    notifyMessageIDs.append(messageID)
                    notifyRoomIDs.append(room)
                    notifyRoomSequences.append(sequence)
                    notifyMembershipRevisions.append(revision)
                    notifySenderUserIDs.append(sender)
                    notifyIsMentions.append(isMention)
                }
            }
        }

        let loan = (sql as? any ObservedDatabaseHandle)?.loanObservation
        var wakes: [UserSyncWake] = []
        if !rowUserIDs.isEmpty {
            var users = Array(syncUsersSet)
            users.sort(by: postgresUUIDPrecedes)
            // Stable order prevents overlapping multi-account batches taking
            // each other's sequence rows in opposite orders.
            loan?.setSQLPhase(.roomCDCAccountSequenceEnsure)
            try await sql.raw("""
                /* im_account_journal_append */
                INSERT INTO \(unsafeRaw: schema).user_sync_sequences(user_id,next_sequence)
                SELECT u.user_id,0 FROM unnest(\(bind: users)::uuid[]) AS u(user_id)
                WHERE NOT EXISTS (
                    SELECT 1 FROM \(unsafeRaw: schema).user_sync_sequences s
                    WHERE s.user_id=u.user_id
                    OFFSET 0
                )
                ORDER BY u.user_id ON CONFLICT(user_id) DO NOTHING
                """).run()
            loan?.setSQLPhase(.roomCDCAccountSequenceLock)
            let locked = try await sql.raw("""
                /* im_account_journal_append */
                SELECT count(*) AS n FROM (
                    SELECT user_id FROM \(unsafeRaw: schema).user_sync_sequences
                    WHERE user_id=ANY(\(bind: users)::uuid[])
                    ORDER BY user_id FOR UPDATE
                ) AS locked
                """).first()
            guard try locked?.decode(column: "n", as: Int64.self) == Int64(users.count) else {
                throw RoomDispatchError.corruptPersistence
            }
            loan?.setSQLPhase(.roomCDCAccountAppend)
            let result = try await sql.raw("""
                /* im_account_journal_append */
                WITH input AS MATERIALIZED (
                    SELECT entry.*,
                           (TIMESTAMP '2000-01-01 00:00:00'
                               + (created_at_microseconds / 86400000000) * INTERVAL '1 day'
                               + (created_at_microseconds % 86400000000) * INTERVAL '1 microsecond') AT TIME ZONE 'UTC' AS created_at
                    FROM unnest(
                        \(bind: rowUserIDs)::uuid[],\(bind: rowSourceEventIDs)::uuid[],
                        \(bind: rowCreatedAtMicroseconds)::bigint[],
                        \(bind: NullableUUIDArray(values: rowMessageIDs))::uuid[],
                        \(bind: rowRoomIDs)::uuid[],\(bind: rowRoomSequences)::bigint[],
                        \(bind: rowMembershipRevisions)::bigint[],
                        \(bind: NullableUUIDArray(values: rowSenderUserIDs))::uuid[],
                        \(bind: rowIsMentions)::boolean[],\(bind: rowRequiresNotifications)::boolean[],
                        \(bind: ByteaArray(values: rowPayloads))::bytea[]
                    ) WITH ORDINALITY AS entry(user_id,source_event_id,created_at_microseconds,message_id,room_id,
                        room_sequence,membership_revision,sender_user_id,is_mention,requires_notification,payload,ordinal)
                ),
                prior AS MATERIALIZED (
                    SELECT i.*,r.user_sync_sequence AS prior_sequence,r.payload AS prior_payload
                    FROM input i LEFT JOIN \(unsafeRaw: schema).user_state_event_receipts r
                      ON r.user_id=i.user_id AND r.source_event_id=i.source_event_id AND r.projection_kind='room_head'
                ), fresh AS MATERIALIZED (
                    SELECT *,row_number() OVER(PARTITION BY user_id ORDER BY ordinal) AS offset
                    FROM prior WHERE prior_payload IS NULL
                ), counts AS (SELECT user_id,count(*) AS n FROM fresh GROUP BY user_id),
                allocated AS (
                    UPDATE \(unsafeRaw: schema).user_sync_sequences s SET next_sequence=s.next_sequence+c.n
                    FROM counts c WHERE s.user_id=c.user_id AND s.next_sequence<=9223372036854775807-c.n
                    RETURNING s.user_id,s.next_sequence,c.n
                ), ordered_allocated AS MATERIALIZED (
                    SELECT user_id,next_sequence FROM allocated ORDER BY user_id
                ), receipts AS (
                    INSERT INTO \(unsafeRaw: schema).user_state_event_receipts
                        (user_id,source_event_id,projection_kind,payload,source_created_at,user_sync_sequence)
                    SELECT f.user_id,f.source_event_id,'room_head',f.payload,f.created_at,
                           a.next_sequence-a.n+f.offset
                    FROM fresh f JOIN allocated a USING(user_id)
                    RETURNING user_id,source_event_id,user_sync_sequence,payload,source_created_at
                ), logged AS (
                    INSERT INTO \(unsafeRaw: schema).user_sync_log
                        (user_id,user_sync_sequence,source_event_id,projection_kind,payload,created_at)
                    SELECT user_id,user_sync_sequence,source_event_id,'room_head',payload,source_created_at
                    FROM receipts ORDER BY user_id,user_sync_sequence
                    RETURNING user_id,source_event_id
                ), notified AS (
                    INSERT INTO \(unsafeRaw: schema).account_notification_outbox
                        (user_id,source_event_id,message_id,room_id,room_sequence,membership_revision,
                         sender_user_id,is_mention,created_at,next_attempt_at)
                    SELECT i.user_id,i.source_event_id,i.message_id,i.room_id,i.room_sequence,i.membership_revision,
                           i.sender_user_id,i.is_mention,i.created_at,i.created_at
                    FROM fresh i WHERE i.requires_notification
                    ON CONFLICT (user_id, source_event_id) DO NOTHING
                )
                SELECT (SELECT count(*) FROM prior WHERE prior_payload IS NOT NULL
                          AND (prior_payload<>payload OR prior_sequence IS NULL OR prior_sequence<=0)) AS conflicts,
                       (SELECT count(*) FROM fresh) AS expected,
                       (SELECT count(*) FROM logged) AS inserted,
                       COALESCE((SELECT array_agg(user_id ORDER BY user_id) FROM ordered_allocated), '{}'::uuid[]) AS wake_users,
                       COALESCE((SELECT array_agg(next_sequence ORDER BY user_id) FROM ordered_allocated), '{}'::bigint[]) AS wake_sequences
                """).first(decoding: JournalAppendResult.self)
            guard let result, result.conflicts == 0 else { throw UserStateEventError.identityConflict }
            guard result.expected == result.inserted,
                  result.wakeUsers.count == result.wakeSequences.count else {
                throw RoomDispatchError.corruptPersistence
            }
            wakes.reserveCapacity(result.wakeUsers.count)
            for (user, sequence) in zip(result.wakeUsers, result.wakeSequences) {
                guard sequence > 0 else { throw RoomDispatchError.corruptPersistence }
                wakes.append(UserSyncWake(userID: user.uuidString.lowercased(), highWatermark: UInt64(sequence)))
            }
        }

        if !notifyUserIDs.isEmpty {
            loan?.setSQLPhase(.roomCDCAccountAppend)
            try await sql.raw("""
                /* im_account_notification_only_append */
                WITH input AS MATERIALIZED (
                    SELECT entry.*,
                           (TIMESTAMP '2000-01-01 00:00:00'
                               + (created_at_microseconds / 86400000000) * INTERVAL '1 day'
                               + (created_at_microseconds % 86400000000) * INTERVAL '1 microsecond') AT TIME ZONE 'UTC' AS created_at
                    FROM unnest(
                        \(bind: notifyUserIDs)::uuid[],\(bind: notifySourceEventIDs)::uuid[],
                        \(bind: notifyCreatedAtMicroseconds)::bigint[],
                        \(bind: notifyMessageIDs)::uuid[],\(bind: notifyRoomIDs)::uuid[],
                        \(bind: notifyRoomSequences)::bigint[],\(bind: notifyMembershipRevisions)::bigint[],
                        \(bind: notifySenderUserIDs)::uuid[],\(bind: notifyIsMentions)::boolean[]
                    ) AS entry(user_id,source_event_id,created_at_microseconds,message_id,room_id,
                        room_sequence,membership_revision,sender_user_id,is_mention)
                )
                INSERT INTO \(unsafeRaw: schema).account_notification_outbox
                    (user_id,source_event_id,message_id,room_id,room_sequence,membership_revision,
                     sender_user_id,is_mention,created_at,next_attempt_at)
                SELECT i.user_id,i.source_event_id,i.message_id,i.room_id,i.room_sequence,i.membership_revision,
                       i.sender_user_id,i.is_mention,i.created_at,i.created_at
                FROM input i
                WHERE NOT EXISTS (
                    SELECT 1 FROM \(unsafeRaw: schema).account_notification_deliveries d
                    WHERE d.user_id=i.user_id AND d.source_event_id=i.source_event_id
                )
                ON CONFLICT (user_id, source_event_id) DO NOTHING
                """).run()
        }
        return wakes
    }
}

private struct RoomHeadPayloadCacheKey: Hashable {
    let roomID: UUID
    let roomSequence: UInt64
    let membershipRevision: UInt64
    let messageID: UUID?
    let senderUserID: UUID?
    let isMention: Bool
}

func postgresUUIDPrecedes(_ lhs: UUID, _ rhs: UUID) -> Bool {
    withUnsafeBytes(of: lhs.uuid) { left in
        withUnsafeBytes(of: rhs.uuid) { right in
            left.lexicographicallyPrecedes(right)
        }
    }
}

struct ByteaArray: Encodable, PostgresNonThrowingEncodable {
    let values: [Data]

    static var psqlType: PostgresDataType { .byteaArray }
    static var psqlFormat: PostgresFormat { .binary }

    func encode<Encoder: PostgresJSONEncoder>(into buffer: inout ByteBuffer,
                                             context: PostgresEncodingContext<Encoder>) {
        buffer.writeInteger(Int32(values.isEmpty ? 0 : 1))
        buffer.writeInteger(Int32(0))
        buffer.writeInteger(PostgresDataType.bytea.rawValue)
        guard !values.isEmpty else { return }
        buffer.writeInteger(Int32(values.count))
        buffer.writeInteger(Int32(1))
        for value in values {
            buffer.writeInteger(Int32(value.count))
            buffer.writeBytes(value)
        }
    }
}

/// PostgresNIO's native array binding requires non-optional elements.
private struct NullableUUIDArray: Encodable, PostgresNonThrowingEncodable {
    let values: [UUID?]

    static var psqlType: PostgresDataType { .uuidArray }
    static var psqlFormat: PostgresFormat { .binary }

    func encode<Encoder: PostgresJSONEncoder>(into buffer: inout ByteBuffer,
                                             context: PostgresEncodingContext<Encoder>) {
        buffer.writeInteger(Int32(values.isEmpty ? 0 : 1))
        buffer.writeInteger(Int32(values.contains(where: { $0 == nil }) ? 1 : 0))
        buffer.writeInteger(PostgresDataType.uuid.rawValue)
        guard !values.isEmpty else { return }
        buffer.writeInteger(Int32(values.count))
        buffer.writeInteger(Int32(1))
        for value in values {
            if let value {
                buffer.writeInteger(Int32(16))
                value.encode(into: &buffer, context: context)
            } else {
                buffer.writeInteger(Int32(-1))
            }
        }
    }
}

private struct JournalAppendResult: Decodable {
    let conflicts: Int64
    let expected: Int64
    let inserted: Int64
    let wakeUsers: [UUID]
    let wakeSequences: [Int64]

    enum CodingKeys: String, CodingKey {
        case conflicts, expected, inserted
        case wakeUsers = "wake_users"
        case wakeSequences = "wake_sequences"
    }
}

extension PostgresUserStateEventProjector {
    /// Receipt, account sequence, wake intent and notification responsibility
    /// commit together. Replaying after source-ACK loss never recreates a sent alert.
    package func projectRoomChange(_ fact: RoomDispatchFact, to userID: UserID) async throws -> UInt64 {
        let event = try accountRoomChangeEvent(fact, userID: userID)
        return try await projectResolved(event, notification: fact.requiresNotification(for: userID) ? fact : nil).sequence
    }
}

func accountRoomChangeEvent(_ fact: RoomDispatchFact, userID: UserID) throws -> UserStateEvent {
    let head = try AccountRoomHead(roomID: fact.roomID, roomSequence: fact.roomSequence,
        membershipRevision: fact.membershipRevision)
    guard let roomUUID = head.roomID.uuidValue else { throw UserStateEventError.invalidEvent }
    let senderUUID: UUID?
    if fact.messageID != nil {
        guard let sender = fact.senderID?.uuidValue else { throw RoomDispatchError.corruptPersistence }
        senderUUID = sender
    } else {
        senderUUID = nil
    }
    // Keep all immutable notification facts in the receipt identity too.
    let wire = makePersonalRoomHeadPayload(
        roomID: roomUUID,
        roomSequence: head.roomSequence,
        membershipRevision: head.membershipRevision,
        messageID: fact.messageID,
        senderUserID: senderUUID,
        isMention: fact.mentionsEveryone || fact.mentionedUserIDs.contains(userID)
    )
    return try UserStateEvent(sourceEventID: .init(uuid: fact.eventID), userID: userID,
        kind: .roomHead, wirePayload: wire, createdAt: fact.createdAtTimestamp)
}

private func makePersonalRoomHeadPayload(
    roomID: UUID,
    roomSequence: UInt64,
    membershipRevision: UInt64,
    messageID: UUID?,
    senderUserID: UUID?,
    isMention: Bool
) -> IMPersonalSyncPayload {
    var roomHead = IMPersonalRoomHeadPayload()
    roomHead.roomID = roomID.wireBytes
    roomHead.roomSequence = roomSequence
    roomHead.membershipRevision = membershipRevision
    if let messageID, let senderUserID {
        roomHead.messageID = messageID.wireBytes
        roomHead.senderUserID = senderUserID.wireBytes
        roomHead.isMention = isMention
    }
    var wire = IMPersonalSyncPayload()
    wire.roomHead = roomHead
    return wire
}
