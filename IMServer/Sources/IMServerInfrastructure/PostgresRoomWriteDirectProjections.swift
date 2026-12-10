import Foundation
import IMCore
import IMRealtimeProtocol
import IMServerContracts
import SQLKit

// 两种形式都在 Store 已选定且已围栏化的事务上写入。
enum RoomWriteDirectProjectionPath {
    /// 追加单聊接受后的投影。
    ///
    /// 只有在其首条消息于同一个事务中通过拉黑、陌生人偏好与配额检查之后，
    /// 才会把一个尚未开启的单聊配对展示给接收者。
    /// 首条消息的房间发现资料进入接收者个人状态流，
    /// 因此恢复房间日志前已有稳定的会话身份。
    static func appendBatch(
        for appends: [PreparedDirectRoomLogAppend],
        profileDatabase: (any SQLDatabase)? = nil,
        sql: any SQLDatabase
    ) async throws -> [DirectPostAcceptanceProjectionChanges] {
        guard !appends.isEmpty else { return [] }
        guard appends.contains(where: {
            !$0.directContext.senderProfileVisibleToRecipient
                || $0.directContext.senderCanSend != true
        }) else {
            return Array(
                repeating: .init(
                    senderCapabilityInserted: false,
                    recipientProfileInserted: false
                ),
                count: appends.count
            )
        }
        guard appends.count <= 256 else { throw RoomWriteStoreError.corruptPersistenceState }

        var producedCapabilities = Set<String>()
        var producedProfiles = Set<String>()
        let inputs = try appends.enumerated().map { ordinal, append in
            let key = "\(append.roomID.uuidString)|\(append.senderID.uuidString)"
            let visible = append.directContext.senderProfileVisibleToRecipient || producedProfiles.contains(key)
            let capable = append.directContext.senderCanSend == true || producedCapabilities.contains(key)
            producedProfiles.insert(key)
            producedCapabilities.insert(key)
            return DirectPostAcceptanceProjectionInput(
                ordinal: Int64(ordinal),
                roomID: append.roomID,
                senderID: append.senderID,
                recipientID: append.directContext.recipientID,
                senderProfileVisibleToRecipient: visible,
                senderCanSend: capable,
                sourceEventID: append.input.eventID,
                createdAtPostgresMicroseconds: try roomWritePostgresMicroseconds(append.now),
                createdAtMilliseconds: try gatewayMilliseconds(roomWritePersistedDate(append.now)),
                stateVersion: append.input.timelineSequence
            )
        }

        let neededProfileSenders = Array(Set(inputs.filter { !$0.senderProfileVisibleToRecipient }.map(\.senderID)))
        let profilesBySender = try await loadActiveProfiles(
            for: neededProfileSenders,
            database: profileDatabase ?? sql
        )
        let neededProfileRooms = Array(Set(inputs.filter { !$0.senderProfileVisibleToRecipient }.map(\.roomID)))
        let roomCreatedAtByID = try await loadRoomCreatedAtMilliseconds(
            for: neededProfileRooms,
            sql: sql
        )

        var encodedEvents: [EncodedDirectProjectionEventInput] = []
        var expectedChanges: [DirectPostAcceptanceProjectionChanges] = []
        expectedChanges.reserveCapacity(inputs.count)

        for input in inputs {
            var capabilityInserted = false
            var profileInserted = false
            if input.senderCanSend != true {
                let stateVersion = try persistenceUnsigned(
                    input.stateVersion,
                    invalid: RoomWriteStoreError.corruptPersistenceState
                )
                let payloadBytes = try encodeDirectSendingCapabilityPayload(
                    roomID: input.roomID,
                    canSend: true,
                    stateVersion: stateVersion,
                    updatedAtMs: input.createdAtMilliseconds
                )
                encodedEvents.append(.init(
                    ordinal: input.ordinal,
                    eventOrder: 0,
                    roomID: input.roomID,
                    userID: input.senderID,
                    sourceEventID: input.sourceEventID,
                    projectionKind: "direct_sending_capability",
                    payload: payloadBytes,
                    createdAtPostgresMicroseconds: input.createdAtPostgresMicroseconds
                ))
                capabilityInserted = true
            }
            if !input.senderProfileVisibleToRecipient {
                guard let profile = profilesBySender[input.senderID],
                      let roomCreatedAtMs = roomCreatedAtByID[input.roomID]
                else {
                    throw RoomWriteStoreError.corruptPersistenceState
                }
                let payloadBytes = try encodeDirectRoomProfilePayload(
                    roomID: input.roomID,
                    targetUserID: input.senderID,
                    profile: profile,
                    roomCreatedAtMs: roomCreatedAtMs
                )
                encodedEvents.append(.init(
                    ordinal: input.ordinal,
                    eventOrder: 1,
                    roomID: input.roomID,
                    userID: input.recipientID,
                    sourceEventID: input.sourceEventID,
                    projectionKind: "direct_room_profile",
                    payload: payloadBytes,
                    createdAtPostgresMicroseconds: input.createdAtPostgresMicroseconds
                ))
                profileInserted = true
            }
            expectedChanges.append(.init(
                senderCapabilityInserted: capabilityInserted,
                recipientProfileInserted: profileInserted
            ))
        }

        let inputOrdinals = inputs.map(\.ordinal)
        let inputRoomIDs = inputs.map(\.roomID)
        let inputSenderIDs = inputs.map(\.senderID)
        let inputVisibles = inputs.map(\.senderProfileVisibleToRecipient)
        let inputHasSenderCanSend = inputs.map { $0.senderCanSend != nil }
        let inputRawSenderCanSend = inputs.map { $0.senderCanSend ?? false }

        let eventOrdinals = encodedEvents.map(\.ordinal)
        let eventOrders = encodedEvents.map(\.eventOrder)
        let eventRoomIDs = encodedEvents.map(\.roomID)
        let eventUserIDs = encodedEvents.map(\.userID)
        let eventSourceEventIDs = encodedEvents.map(\.sourceEventID)
        let eventProjectionKinds = encodedEvents.map(\.projectionKind)
        let eventPayloads = encodedEvents.map(\.payload)
        let eventCreatedAtMicroseconds = encodedEvents.map(\.createdAtPostgresMicroseconds)

        guard let summary = try await sql.raw("""
            WITH input AS MATERIALIZED (
                SELECT input.ordinal, input.room_id, input.sender_id,
                       input.sender_profile_visible_to_recipient,
                       CASE WHEN input.has_sender_can_send THEN input.raw_sender_can_send ELSE NULL END AS sender_can_send
                FROM unnest(
                    \(bind: inputOrdinals)::bigint[],
                    \(bind: inputRoomIDs)::uuid[],
                    \(bind: inputSenderIDs)::uuid[],
                    \(bind: inputVisibles)::boolean[],
                    \(bind: inputHasSenderCanSend)::boolean[],
                    \(bind: inputRawSenderCanSend)::boolean[]
                ) AS input(
                    ordinal,
                    room_id,
                    sender_id,
                    sender_profile_visible_to_recipient,
                    has_sender_can_send,
                    raw_sender_can_send
                )
            ), needed AS MATERIALIZED (
                SELECT *
                FROM input
                WHERE NOT sender_profile_visible_to_recipient
                   OR sender_can_send IS DISTINCT FROM TRUE
            ), projection_events AS MATERIALIZED (
                SELECT event.ordinal, event.event_order, event.room_id, event.user_id,
                       event.source_event_id, event.projection_kind,
                       event.payload,
                       ((TIMESTAMP '2000-01-01 00:00:00'
                         + (event.created_at_postgres_microseconds / 86400000000) * INTERVAL '1 day'
                         + (event.created_at_postgres_microseconds % 86400000000) * INTERVAL '1 microsecond')
                         AT TIME ZONE 'UTC') AS created_at
                FROM unnest(
                    \(bind: eventOrdinals)::bigint[],
                    \(bind: eventOrders)::bigint[],
                    \(bind: eventRoomIDs)::uuid[],
                    \(bind: eventUserIDs)::uuid[],
                    \(bind: eventSourceEventIDs)::uuid[],
                    \(bind: eventProjectionKinds)::text[],
                    \(bind: eventPayloads)::bytea[],
                    \(bind: eventCreatedAtMicroseconds)::bigint[]
                ) AS event(
                    ordinal,
                    event_order,
                    room_id,
                    user_id,
                    source_event_id,
                    projection_kind,
                    payload,
                    created_at_postgres_microseconds
                )
            ), log_insert AS (
                INSERT INTO im.user_state_event_outbox
                    (user_id, source_event_id, projection_kind, payload,
                     created_at, next_attempt_at, source_room_id)
                SELECT event.user_id, event.source_event_id, event.projection_kind,
                       event.payload, event.created_at, event.created_at, event.room_id
                FROM projection_events AS event
                ORDER BY event.user_id, event.ordinal, event.event_order
                RETURNING user_id, source_event_id, projection_kind
            ), pair_mutations AS MATERIALIZED (
                SELECT room_id, array_agg(DISTINCT sender_id ORDER BY sender_id) AS sender_ids
                FROM needed GROUP BY room_id
            ), pair_update AS (
                UPDATE im.direct_room_pairs AS pair
                SET lower_profile_visible_to_higher = CASE
                        WHEN pair.lower_user_id = ANY(mutation.sender_ids) THEN TRUE
                        ELSE pair.lower_profile_visible_to_higher
                    END,
                    higher_profile_visible_to_lower = CASE
                        WHEN pair.higher_user_id = ANY(mutation.sender_ids) THEN TRUE
                        ELSE pair.higher_profile_visible_to_lower
                    END,
                    lower_can_send = CASE
                        WHEN pair.lower_user_id = ANY(mutation.sender_ids) THEN TRUE
                        ELSE pair.lower_can_send
                    END,
                    higher_can_send = CASE
                        WHEN pair.higher_user_id = ANY(mutation.sender_ids) THEN TRUE
                        ELSE pair.higher_can_send
                    END
                FROM pair_mutations AS mutation
                WHERE pair.room_id = mutation.room_id
                  AND cardinality(mutation.sender_ids) BETWEEN 1 AND 2
                  AND mutation.sender_ids <@ ARRAY[pair.lower_user_id, pair.higher_user_id]
                  AND (SELECT count(*) FROM log_insert) = (SELECT count(*) FROM projection_events)
                RETURNING pair.room_id
            )
            SELECT (SELECT count(*)::bigint FROM projection_events) AS expected_event_count,
                   (SELECT count(*)::bigint FROM log_insert) AS inserted_event_count,
                   (SELECT count(*)::bigint FROM pair_mutations) AS expected_pair_count,
                   (SELECT count(*)::bigint FROM pair_update) AS updated_pair_count
            """).first(decoding: DirectProjectionBatchSummaryRow.self),
              summary.expectedEventCount == Int64(encodedEvents.count),
              summary.insertedEventCount == summary.expectedEventCount,
              summary.updatedPairCount == summary.expectedPairCount
        else {
            throw RoomWriteStoreError.corruptPersistenceState
        }
        return expectedChanges
    }
}

extension RoomWriteDirectProjectionPath {
    static func appendSingle(
        roomID: UUID,
        senderID: UUID,
        recipientID: UUID,
        senderProfileVisibleToRecipient: Bool,
        senderCanSend: Bool?,
        sourceEventID: UUID,
        createdAt: Date,
        stateVersion: UInt64,
        profileDatabase: (any SQLDatabase)? = nil,
        sql: any SQLDatabase
    ) async throws -> DirectPostAcceptanceProjectionChanges {
        guard !senderProfileVisibleToRecipient || senderCanSend != true else {
            return .init(senderCapabilityInserted: false, recipientProfileInserted: false)
        }
        let createdAtMilliseconds = try gatewayMilliseconds(roomWritePersistedDate(createdAt))
        let createdAtMicroseconds = try roomWritePostgresMicroseconds(createdAt)

        var encodedEvents: [EncodedDirectProjectionEventInput] = []
        let capabilityInserted: Bool
        if senderCanSend != true {
            let payloadBytes = try encodeDirectSendingCapabilityPayload(
                roomID: roomID,
                canSend: true,
                stateVersion: stateVersion,
                updatedAtMs: createdAtMilliseconds
            )
            encodedEvents.append(.init(
                ordinal: 0,
                eventOrder: 0,
                roomID: roomID,
                userID: senderID,
                sourceEventID: sourceEventID,
                projectionKind: "direct_sending_capability",
                payload: payloadBytes,
                createdAtPostgresMicroseconds: createdAtMicroseconds
            ))
            capabilityInserted = true
        } else {
            capabilityInserted = false
        }

        let profileInserted: Bool
        if !senderProfileVisibleToRecipient {
            let profiles = try await loadActiveProfiles(
                for: [senderID],
                database: profileDatabase ?? sql
            )
            let roomTimes = try await loadRoomCreatedAtMilliseconds(
                for: [roomID],
                sql: sql
            )
            guard let profile = profiles[senderID],
                  let roomCreatedAtMs = roomTimes[roomID]
            else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
            let payloadBytes = try encodeDirectRoomProfilePayload(
                roomID: roomID,
                targetUserID: senderID,
                profile: profile,
                roomCreatedAtMs: roomCreatedAtMs
            )
            encodedEvents.append(.init(
                ordinal: 0,
                eventOrder: 1,
                roomID: roomID,
                userID: recipientID,
                sourceEventID: sourceEventID,
                projectionKind: "direct_room_profile",
                payload: payloadBytes,
                createdAtPostgresMicroseconds: createdAtMicroseconds
            ))
            profileInserted = true
        } else {
            profileInserted = false
        }

        let eventOrders = encodedEvents.map(\.eventOrder)
        let eventUserIDs = encodedEvents.map(\.userID)
        let eventProjectionKinds = encodedEvents.map(\.projectionKind)
        let eventPayloads = encodedEvents.map(\.payload)
        guard let mutation = try await sql.raw("""
            WITH needed AS MATERIALIZED (
                SELECT event.ord, event.user_id, event.projection_kind, event.payload
                FROM unnest(
                    \(bind: eventOrders)::bigint[],
                    \(bind: eventUserIDs)::uuid[],
                    \(bind: eventProjectionKinds)::text[],
                    \(bind: eventPayloads)::bytea[]
                ) AS event(
                    ord,
                    user_id,
                    projection_kind,
                    payload
                )
            ), log_insert AS (
                INSERT INTO im.user_state_event_outbox
                    (user_id, source_event_id, projection_kind, payload,
                     created_at, next_attempt_at, source_room_id)
                SELECT needed.user_id, \(bind: sourceEventID),
                       needed.projection_kind, needed.payload,
                       \(bind: createdAt), \(bind: createdAt), \(bind: roomID)
                FROM needed
                ORDER BY needed.user_id, needed.ord
                RETURNING user_id, projection_kind
            ), pair_update AS (
                UPDATE im.direct_room_pairs AS pair
                SET lower_profile_visible_to_higher = CASE
                        WHEN pair.lower_user_id = \(bind: senderID) THEN TRUE
                        ELSE pair.lower_profile_visible_to_higher
                    END,
                    higher_profile_visible_to_lower = CASE
                        WHEN pair.higher_user_id = \(bind: senderID) THEN TRUE
                        ELSE pair.higher_profile_visible_to_lower
                    END,
                    lower_can_send = CASE
                        WHEN pair.lower_user_id = \(bind: senderID) THEN TRUE
                        ELSE pair.lower_can_send
                    END,
                    higher_can_send = CASE
                        WHEN pair.higher_user_id = \(bind: senderID) THEN TRUE
                        ELSE pair.higher_can_send
                    END
                WHERE pair.room_id = \(bind: roomID)
                  AND (SELECT count(*) FROM log_insert) = (SELECT count(*) FROM needed)
                RETURNING pair.room_id
            )
            SELECT (SELECT count(*)::bigint FROM needed) AS needed_count,
                   (SELECT count(*)::bigint FROM log_insert) AS inserted_count,
                   (SELECT count(*)::bigint FROM pair_update) AS pair_count
            """).first(decoding: DirectSingleProjectionSummaryRow.self),
              mutation.neededCount == Int64(encodedEvents.count),
              mutation.insertedCount == mutation.neededCount,
              mutation.pairCount == 1
        else {
            throw RoomWriteStoreError.corruptPersistenceState
        }
        return .init(
            senderCapabilityInserted: capabilityInserted,
            recipientProfileInserted: profileInserted
        )
    }

    private static func loadActiveProfiles(
        for users: [UUID],
        database: any SQLDatabase
    ) async throws -> [UUID: ActiveSenderProfileSnapshot] {
        guard !users.isEmpty else { return [:] }
        let rows = try await database.raw("""
            SELECT profile.user_id, profile.public_handle, profile.display_name,
                   profile.account_kind, profile.revision,
                   \(directProfileUpdatedAtMillisecondsSQL) AS updated_at_ms
            FROM im.public_user_profiles AS profile
            WHERE profile.user_id = ANY(\(bind: users)::uuid[])
              AND profile.state = 'active'
              AND profile.revision > 0
            """).all(decoding: ActiveSenderProfileRow.self)
        var result: [UUID: ActiveSenderProfileSnapshot] = [:]
        result.reserveCapacity(rows.count)
        for row in rows {
            guard let accountKind = AccountKind(rawValue: row.accountKind) else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
            let revision = try persistenceUnsigned(
                row.revision,
                invalid: RoomWriteStoreError.corruptPersistenceState
            )
            result[row.userID] = .init(
                publicHandle: row.publicHandle,
                displayName: row.displayName,
                accountKind: accountKind,
                revision: revision,
                updatedAtMs: row.updatedAtMs
            )
        }
        return result
    }

    private static func loadRoomCreatedAtMilliseconds(
        for rooms: [UUID],
        sql: any SQLDatabase
    ) async throws -> [UUID: Int64] {
        guard !rooms.isEmpty else { return [:] }
        let rows = try await sql.raw("""
            SELECT room_id, floor(extract(epoch FROM created_at) * 1000)::bigint AS room_created_at_ms
            FROM im.rooms
            WHERE room_id = ANY(\(bind: rooms)::uuid[])
            """).all(decoding: DirectRoomCreatedAtRow.self)
        var result: [UUID: Int64] = [:]
        result.reserveCapacity(rows.count)
        for row in rows {
            result[row.roomID] = row.roomCreatedAtMs
        }
        return result
    }

    private static func encodeDirectSendingCapabilityPayload(
        roomID: UUID,
        canSend: Bool,
        stateVersion: UInt64,
        updatedAtMs: Int64
    ) throws -> Data {
        var wire = IMPersonalDirectSendingCapabilityPayload()
        wire.roomID = roomID.wireBytes
        wire.canSend = canSend
        wire.stateVersion = stateVersion
        wire.updatedAtMs = updatedAtMs
        var envelope = IMPersonalSyncPayload()
        envelope.directSendingCapability = wire
        return try envelope.serializedDeterministicData()
    }

    private static func encodeDirectRoomProfilePayload(
        roomID: UUID,
        targetUserID: UUID,
        profile: ActiveSenderProfileSnapshot,
        roomCreatedAtMs: Int64
    ) throws -> Data {
        var wire = IMPersonalDirectRoomProfilePayload()
        wire.roomID = roomID.wireBytes
        wire.targetUserID = targetUserID.wireBytes
        wire.publicHandle = profile.publicHandle
        wire.displayName = profile.displayName
        wire.accountKind = RealtimeWirePrimitivesCodec.encode(accountKind: profile.accountKind)
        wire.revision = profile.revision
        wire.roomCreatedAtMs = roomCreatedAtMs
        wire.updatedAtMs = profile.updatedAtMs
        var envelope = IMPersonalSyncPayload()
        envelope.directRoomProfile = wire
        return try envelope.serializedDeterministicData()
    }
}

private let directProfileUpdatedAtMillisecondsSQL: SQLQueryString = """
    trunc((
        ((extract(epoch FROM profile.updated_at) - 946684800) * 1000000)::double precision
        / 1000000 - 31622400 + 978307200
    ) * 1000)::bigint
    """

private struct ActiveSenderProfileSnapshot {
    let publicHandle: String
    let displayName: String
    let accountKind: AccountKind
    let revision: UInt64
    let updatedAtMs: Int64
}

private struct ActiveSenderProfileRow: Decodable {
    let userID: UUID
    let publicHandle: String
    let displayName: String
    let accountKind: String
    let revision: Int64
    let updatedAtMs: Int64

    enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case publicHandle = "public_handle"
        case displayName = "display_name"
        case accountKind = "account_kind"
        case revision
        case updatedAtMs = "updated_at_ms"
    }
}

private struct DirectRoomCreatedAtRow: Decodable {
    let roomID: UUID
    let roomCreatedAtMs: Int64

    enum CodingKeys: String, CodingKey {
        case roomID = "room_id"
        case roomCreatedAtMs = "room_created_at_ms"
    }
}

private struct DirectPostAcceptanceProjectionInput {
    let ordinal: Int64
    let roomID: UUID
    let senderID: UUID
    let recipientID: UUID
    let senderProfileVisibleToRecipient: Bool
    let senderCanSend: Bool?
    let sourceEventID: UUID
    let createdAtPostgresMicroseconds: Int64
    let createdAtMilliseconds: Int64
    let stateVersion: Int64
}

private struct EncodedDirectProjectionEventInput {
    let ordinal: Int64
    let eventOrder: Int64
    let roomID: UUID
    let userID: UUID
    let sourceEventID: UUID
    let projectionKind: String
    let payload: Data
    let createdAtPostgresMicroseconds: Int64
}

private struct DirectProjectionBatchSummaryRow: Decodable {
    let expectedEventCount: Int64
    let insertedEventCount: Int64
    let expectedPairCount: Int64
    let updatedPairCount: Int64

    enum CodingKeys: String, CodingKey {
        case expectedEventCount = "expected_event_count"
        case insertedEventCount = "inserted_event_count"
        case expectedPairCount = "expected_pair_count"
        case updatedPairCount = "updated_pair_count"
    }
}

private struct DirectSingleProjectionSummaryRow: Decodable {
    let neededCount: Int64
    let insertedCount: Int64
    let pairCount: Int64

    enum CodingKeys: String, CodingKey {
        case neededCount = "needed_count"
        case insertedCount = "inserted_count"
        case pairCount = "pair_count"
    }
}
