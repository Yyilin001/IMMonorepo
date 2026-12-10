import IMServerContracts
import Foundation
import IMCore
import IMRealtimeProtocol
import SQLKit

enum MessageProjectionStateStorage: String, Sendable {
    case inline
    case roomEvent = "room_event"
}

struct StoredMessageProjectionState: Equatable, Sendable {
    let stateID: UUID
    let messageID: UUID
    let roomID: UUID
    let messageRevision: Int64
    let variantKey: Int16
    let originEventID: UUID
    let stateEventID: UUID?
    let isWithdrawn: Bool
    let payloadSchemaVersion: Int16
    let payloadData: Data
    let createdAt: Date

    init(
        stateID: UUID,
        messageID: UUID,
        roomID: UUID,
        messageRevision: Int64,
        variantKey: Int16,
        originEventID: UUID,
        stateEventID: UUID?,
        isWithdrawn: Bool,
        payloadSchemaVersion: Int16,
        payloadData: Data,
        createdAt: Date
    ) {
        self.stateID = stateID
        self.messageID = messageID
        self.roomID = roomID
        self.messageRevision = messageRevision
        self.variantKey = variantKey
        self.originEventID = originEventID
        self.stateEventID = stateEventID
        self.isWithdrawn = isWithdrawn
        self.payloadSchemaVersion = payloadSchemaVersion
        self.payloadData = payloadData
        self.createdAt = createdAt
    }

    init(
        state: MessageProjectionState,
        originEventID: UUID,
        stateEventID: UUID?,
        variantKey: Int16 = 0,
        createdAt: Date
    ) throws {
        guard let messageID = state.messageID.uuidValue,
              let roomID = state.roomID.uuidValue,
              state.messageRevision <= UInt64(Int64.max)
        else { throw MessageProjectionStatePersistenceError.corruptPersistence }
        let revision = Int64(state.messageRevision)
        self.stateID = try messageProjectionStateID(
            messageID: messageID,
            messageRevision: revision,
            variantKey: variantKey
        )
        self.messageID = messageID
        self.roomID = roomID
        self.messageRevision = revision
        self.variantKey = variantKey
        self.originEventID = originEventID
        self.stateEventID = stateEventID
        self.isWithdrawn = state.isWithdrawn
        self.payloadSchemaVersion = MessageProjectionState.payloadSchemaVersion
        self.payloadData = try state.encodedPayloadData()
        self.createdAt = createdAt
    }

    var state: MessageProjectionState {
        get throws {
            let decoded = try MessageProjectionState(payloadData: payloadData)
            guard messageRevision > 0,
                  decoded.messageID.uuidValue == messageID,
                  decoded.roomID.uuidValue == roomID,
                  decoded.messageRevision == UInt64(messageRevision),
                  decoded.isWithdrawn == isWithdrawn,
                  payloadSchemaVersion == MessageProjectionState.payloadSchemaVersion,
                  try messageProjectionStateID(
                    messageID: messageID,
                    messageRevision: messageRevision,
                    variantKey: variantKey
                  ) == stateID
            else { throw MessageProjectionStatePersistenceError.corruptPersistence }
            return decoded
        }
    }
}

struct PostgresMessageProjectionStateRepository: Sendable {
    let schema: String

    init(schema: String = "im") {
        precondition(schema.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil)
        self.schema = schema
    }

    func persist(
        _ value: StoredMessageProjectionState,
        storage: MessageProjectionStateStorage = .inline,
        persistedCreatedAt: PersistenceTimestamp? = nil,
        sql: any SQLDatabase
    ) async throws {
        let createdAt = try persistedCreatedAt ?? PersistenceTimestamp(date: value.createdAt)
        let inlinePayload: Data? = storage == .inline ? value.payloadData : nil
        let verified = try await sql.raw("""
            WITH validated AS MATERIALIZED (
                SELECT 1
                WHERE \(bind: storage.rawValue) = 'inline'
                   OR (
                       \(bind: storage.rawValue) = 'room_event'
                       AND EXISTS (
                           SELECT 1
                           FROM \(unsafeRaw: table("room_events")) AS event
                           WHERE event.event_id = \(bind: value.stateEventID)
                             AND event.room_id = \(bind: value.roomID)
                             AND event.event_type = 'message.accepted'
                             AND event.message_id = \(bind: value.messageID)
                             AND event.message_revision = \(bind: value.messageRevision)
                             AND event.payload_storage = 'inline'
                             AND event.payload = \(bind: value.payloadData)
                       )
                   )
            ), inserted AS (
                INSERT INTO \(unsafeRaw: table("message_projection_states"))
                (state_id, message_id, room_id, message_revision, variant_key,
                 origin_event_id, state_event_id, is_withdrawn,
                 payload_schema_version, payload, created_at, payload_storage)
                SELECT \(bind: value.stateID), \(bind: value.messageID), \(bind: value.roomID),
                       \(bind: value.messageRevision), \(bind: value.variantKey),
                       \(bind: value.originEventID), \(bind: value.stateEventID),
                       \(bind: value.isWithdrawn), \(bind: value.payloadSchemaVersion),
                       \(bind: inlinePayload),
                       \(bind: createdAt), \(bind: storage.rawValue)
                FROM validated
                ON CONFLICT DO NOTHING
                RETURNING 1
            )
            SELECT CASE
                WHEN EXISTS (SELECT 1 FROM inserted)
                  OR EXISTS (
                    SELECT 1
                    FROM \(unsafeRaw: table("message_projection_state_values"))
                    WHERE state_id = \(bind: value.stateID)
                      AND message_id = \(bind: value.messageID)
                      AND room_id = \(bind: value.roomID)
                      AND message_revision = \(bind: value.messageRevision)
                      AND variant_key = \(bind: value.variantKey)
                      AND origin_event_id = \(bind: value.originEventID)
                      AND state_event_id IS NOT DISTINCT FROM \(bind: value.stateEventID)
                      AND is_withdrawn = \(bind: value.isWithdrawn)
                      AND payload_schema_version = \(bind: value.payloadSchemaVersion)
                      AND payload = \(bind: value.payloadData)
                  )
                THEN 1 ELSE 0
            END AS value
            """).first(decoding: MessageProjectionStateExistsRow.self)
        guard verified?.value == 1 else {
            guard let concurrentReplay = try await sql.raw("""
                SELECT 1 AS value
                FROM \(unsafeRaw: table("message_projection_state_values"))
                WHERE state_id = \(bind: value.stateID)
                  AND message_id = \(bind: value.messageID)
                  AND room_id = \(bind: value.roomID)
                  AND message_revision = \(bind: value.messageRevision)
                  AND variant_key = \(bind: value.variantKey)
                  AND origin_event_id = \(bind: value.originEventID)
                  AND state_event_id IS NOT DISTINCT FROM \(bind: value.stateEventID)
                  AND is_withdrawn = \(bind: value.isWithdrawn)
                  AND payload_schema_version = \(bind: value.payloadSchemaVersion)
                  AND payload = \(bind: value.payloadData)
                """).first(decoding: MessageProjectionStateExistsRow.self),
                  concurrentReplay.value == 1
            else {
                throw MessageProjectionStatePersistenceError.conflictingState
            }
            return
        }
    }

    func load(
        messageID: UUID,
        revision: Int64,
        variantKey: Int16 = 0,
        sql: any SQLDatabase
    ) async throws -> StoredMessageProjectionState? {
        guard revision > 0, variantKey >= 0 else {
            throw MessageProjectionStatePersistenceError.corruptPersistence
        }
        return try await sql.raw("""
            SELECT state_id, message_id, room_id, message_revision, variant_key,
                   origin_event_id, state_event_id, is_withdrawn,
                   payload_schema_version, payload, created_at
            FROM \(unsafeRaw: table("message_projection_state_values"))
            WHERE message_id = \(bind: messageID)
              AND message_revision = \(bind: revision)
              AND variant_key = \(bind: variantKey)
            """).first(decoding: MessageProjectionStateRow.self)?.value
    }

    func load(
        stateID: UUID,
        sql: any SQLDatabase
    ) async throws -> StoredMessageProjectionState? {
        try await sql.raw("""
            SELECT state_id, message_id, room_id, message_revision, variant_key,
                   origin_event_id, state_event_id, is_withdrawn,
                   payload_schema_version, payload, created_at
            FROM \(unsafeRaw: table("message_projection_state_values"))
            WHERE state_id = \(bind: stateID)
            """).first(decoding: MessageProjectionStateRow.self)?.value
    }

    func loadCurrentOrMaterialize(
        messageID: UUID,
        revision: Int64,
        sql: any SQLDatabase
    ) async throws -> StoredMessageProjectionState {
        if let existing = try await load(messageID: messageID, revision: revision, sql: sql) {
            _ = try existing.state
            return existing
        }
        guard let source = try await sql.raw("""
            SELECT message.message_id,
                   message.room_id,
                   message.room_sequence,
                   message.timeline_sequence,
                   message.sender_user_id,
                   message.text_body,
                   message.rich_entities::text AS entities_json,
                   message.reply_to_message_id,
                   message.forwarded_from_message_id,
                   message.forwarded_from_user_id,
                   message.withdrawn_at,
                   message.accepted_event_storage,
                   CASE
                       WHEN message.accepted_event_storage = 'message_row'
                       THEN message.accepted_event_id
                       ELSE accepted.event_id
                   END AS origin_event_id,
                   accepted.payload AS accepted_payload,
                   accepted.payload_storage AS accepted_payload_storage,
                   message.created_at
            FROM \(unsafeRaw: table("messages")) AS message
            LEFT JOIN \(unsafeRaw: table("room_events")) AS accepted
              ON message.accepted_event_storage = 'room_event'
             AND accepted.room_id = message.room_id
             AND accepted.room_sequence = message.room_sequence
             AND accepted.event_type = 'message.accepted'
             AND accepted.message_id = message.message_id
            WHERE message.message_id = \(bind: messageID)
              AND message.content_revision = \(bind: revision)
              AND (
                  (
                      message.accepted_event_storage = 'message_row'
                      AND message.accepted_event_id IS NOT NULL
                      AND message.accepted_membership_revision IS NOT NULL
                  )
                  OR accepted.event_id IS NOT NULL
              )
            """).first(decoding: MessageProjectionStateMaterializationRow.self),
              source.withdrawnAt == nil,
              let entityData = source.entitiesJSON.data(using: .utf8)
        else { throw MessageProjectionStatePersistenceError.corruptPersistence }
        let entities: [MessageEntity]
        do {
            entities = try ServerJSON.decode([MessageEntity].self, from: entityData)
        } catch {
            throw MessageProjectionStatePersistenceError.corruptPersistence
        }
        let accepted: MessageProjectionState
        if source.acceptedEventStorage == "room_event",
           source.acceptedPayloadStorage == "inline",
           let acceptedPayload = source.acceptedPayload {
            accepted = try MessageProjectionState(payloadData: acceptedPayload)
        } else {
            guard source.roomSequence > 0, source.timelineSequence > 0 else {
                throw MessageProjectionStatePersistenceError.corruptPersistence
            }
            let createdAtMs = try gatewayMilliseconds(source.createdAt.date)
            accepted = try MessageProjectionState(
                messageID: MessageID(uuid: source.messageID),
                roomID: RoomID(uuid: source.roomID),
                acceptedRoomSequence: UInt64(source.roomSequence),
                timelineSequence: UInt64(source.timelineSequence),
                senderUserID: UserID(uuid: source.senderUserID),
                acceptedAtUnixMilliseconds: createdAtMs,
                messageRevision: 1,
                text: source.text,
                mediaIDs: [],
                mediaPresentations: [],
                mentionUserIDs: [],
                mentionsEveryone: false,
                entities: entities,
                replyToMessageID: source.replyToMessageID.map(MessageID.init(uuid:)),
                forwardedFromMessageID: source.forwardedFromMessageID.map(MessageID.init(uuid:)),
                forwardedFromUserID: source.forwardedFromUserID.map(UserID.init(uuid:)),
                isWithdrawn: false
            )
        }
        let restored: MessageProjectionState
        do {
            restored = try accepted.restoringActiveRevision(
                UInt64(revision),
                text: source.text,
                entities: entities
            )
        } catch {
            throw MessageProjectionStatePersistenceError.corruptPersistence
        }
        let value = try StoredMessageProjectionState(
            state: restored,
            originEventID: source.originEventID,
            stateEventID: revision == 1 ? source.originEventID : nil,
            createdAt: source.createdAt.date
        )
        try await persist(value, persistedCreatedAt: source.createdAt, sql: sql)
        return value
    }

    private func table(_ name: String) -> String { "\(schema).\(name)" }
}

enum MessageProjectionStatePersistenceError: Error, Equatable, Sendable {
    case conflictingState
    case corruptPersistence
}

private struct MessageProjectionStateExistsRow: Decodable { let value: Int }

private struct MessageProjectionStateRow: Decodable {
    let stateID: UUID
    let messageID: UUID
    let roomID: UUID
    let messageRevision: Int64
    let variantKey: Int16
    let originEventID: UUID
    let stateEventID: UUID?
    let isWithdrawn: Bool
    let payloadSchemaVersion: Int16
    let payloadData: Data
    let createdAt: Date

    var value: StoredMessageProjectionState {
        .init(
            stateID: stateID,
            messageID: messageID,
            roomID: roomID,
            messageRevision: messageRevision,
            variantKey: variantKey,
            originEventID: originEventID,
            stateEventID: stateEventID,
            isWithdrawn: isWithdrawn,
            payloadSchemaVersion: payloadSchemaVersion,
            payloadData: payloadData,
            createdAt: createdAt
        )
    }

    private enum CodingKeys: String, CodingKey {
        case stateID = "state_id"
        case messageID = "message_id"
        case roomID = "room_id"
        case messageRevision = "message_revision"
        case variantKey = "variant_key"
        case originEventID = "origin_event_id"
        case stateEventID = "state_event_id"
        case isWithdrawn = "is_withdrawn"
        case payloadSchemaVersion = "payload_schema_version"
        case payloadData = "payload"
        case createdAt = "created_at"
    }
}

private struct MessageProjectionStateMaterializationRow: Decodable {
    let messageID: UUID
    let roomID: UUID
    let roomSequence: Int64
    let timelineSequence: Int64
    let senderUserID: UUID
    let text: String
    let entitiesJSON: String
    let replyToMessageID: UUID?
    let forwardedFromMessageID: UUID?
    let forwardedFromUserID: UUID?
    let withdrawnAt: Date?
    let acceptedEventStorage: String
    let originEventID: UUID
    let acceptedPayload: Data?
    let acceptedPayloadStorage: String?
    let createdAt: PersistenceTimestamp

    private enum CodingKeys: String, CodingKey {
        case messageID = "message_id"
        case roomID = "room_id"
        case roomSequence = "room_sequence"
        case timelineSequence = "timeline_sequence"
        case senderUserID = "sender_user_id"
        case text = "text_body"
        case entitiesJSON = "entities_json"
        case replyToMessageID = "reply_to_message_id"
        case forwardedFromMessageID = "forwarded_from_message_id"
        case forwardedFromUserID = "forwarded_from_user_id"
        case withdrawnAt = "withdrawn_at"
        case acceptedEventStorage = "accepted_event_storage"
        case originEventID = "origin_event_id"
        case acceptedPayload = "accepted_payload"
        case acceptedPayloadStorage = "accepted_payload_storage"
        case createdAt = "created_at"
    }
}
