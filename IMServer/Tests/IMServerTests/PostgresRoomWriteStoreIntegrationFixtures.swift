@testable import IMServerApplication
@testable import IMServerContracts
import FluentKit
import FluentPostgresDriver
import Foundation
import IMCore
import IMRealtimeProtocol
@testable import IMServer
@testable import IMServerInfrastructure
import SQLKit
import SwiftProtobuf
import PostgresKit
import Testing
import Vapor

// Shared database topology and canonical room seed for the serialized room-write suite.
extension PostgresRoomWriteStoreIntegrationTests {
    func withRoomWriteSchema(
        maxConnectionsPerEventLoop: Int = 1,
        _ body: (DatabaseResources, any SQLDatabase) async throws -> Void
    ) async throws {
        try await withRoomWriteSchema(maxConnectionsPerEventLoop: maxConnectionsPerEventLoop) { resources, sql, _ in
            try await body(resources, sql)
        }
    }

    func withRoomWriteSchema(
        maxConnectionsPerEventLoop: Int = 1,
        _ body: (DatabaseResources, any SQLDatabase, String) async throws -> Void
    ) async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1" else { return }
        let url = try #require(environment["IM_POSTGRES_TEST_DATABASE_URL"])
        try await withDatabaseTestResources { resources in
            resources.databases.use(try .postgres(url: url, maxConnectionsPerEventLoop: maxConnectionsPerEventLoop), as: .psql, isDefault: true)
            try await withFreshRoomSchema(on: resources.database(.psql)) { sql in
                try await body(resources, sql, url)
            }
        }
    }

    /// A committed CREATE owns this schema. An unsuccessful install never permits a DROP.
    func withFreshRoomSchema(on database: any Database, preserveSessionTimeouts: Bool = false,
        _ body: (any SQLDatabase) async throws -> Void) async throws {
        let sql = try #require(database as? any SQLDatabase)
        try await database.transaction { connection in
            try await installSchema(on: #require(connection as? any SQLDatabase), preserveSessionTimeouts: preserveSessionTimeouts)
        }
        do {
            try await body(sql)
        } catch {
            try? await sql.raw("DROP SCHEMA im CASCADE").run()
            throw error
        }
        try await sql.raw("DROP SCHEMA im CASCADE").run()
    }

    func withSeededRoom(_ capacity: GroupCapacityClass = .standard,
        _ body: (any Database, any SQLDatabase) async throws -> Void) async throws {
        try await withRoomWriteSchema(maxConnectionsPerEventLoop: 4) { resources, sql in
            try await seedRoom(capacityClass: capacity, on: sql)
            try await body(resources.database(.psql), sql)
        }
    }

    /// SQL lifecycle fixture; byte verification belongs to adapter/service tests.
    internal func createResourceUpload(_ input: ResourceUploadRequest, device: DeviceID,
        store: PostgresResourceLifecycleStore, expiresAt: Date, now: Date
    ) async throws -> PersistedResourceUpload {
        try await store.create(homeKind: "room", homeID: roomUUID, usageKind: "message_attachment", actor: senderUUID,
            device: device.uuidValue!, operation: input.operationID.uuidValue!, mediaID: input.mediaID.uuidValue!, contentType: input.contentType,
            byteCount: input.byteCount, requestJSON: String(decoding: JSONEncoder().encode(input), as: UTF8.self),
            allocate: { try .init(placementID: UUID(), binding: .init(id: "room-resource-fixture", configurationRevision: 1), handle: Data(input.mediaID.rawValue.utf8)) },
            expiresAt: expiresAt, now: now)
    }

    internal func prepareDownloadableResource(mediaID: MediaID, device: DeviceID, database: any Database, dimensions: ResourceImageDimensions? = nil, contentType: String = "image/png", durationMilliseconds: Int64? = nil) async throws {
        let base = Date(timeIntervalSince1970: 1_750_000_000)
        let uploads = PostgresResourceLifecycleStore(database: database, authorize: { _ in })
        let input = try ResourceUploadRequest(operationID: .init(uuid: UUID()), mediaID: mediaID, usage: .messageAttachment(roomID),
            contentType: contentType, byteCount: 42, checksum: .init(value: String(repeating: "a", count: 64)))
        let upload = try await createResourceUpload(input, device: device, store: uploads, expiresAt: base.addingTimeInterval(600), now: base)
        let claim = try await uploads.claimFinalize(session: upload.sessionID, generation: 1, actor: senderUUID, device: device.uuidValue!, now: base)
        try await uploads.publish(claim, facts: .init(reference: claim.placement, byteCount: 42, sha256: Data(repeating: 0xaa, count: 32)),
            actor: senderUUID, device: device.uuidValue!, now: base)
        if let dimensions {
            let sql = try #require(database as? any SQLDatabase)
            try await sql.raw("UPDATE im.resource_catalog SET pixel_width=\(bind: dimensions.width),pixel_height=\(bind: dimensions.height) WHERE media_id=\(bind: mediaID.uuidValue!)").run()
        }
        if let durationMilliseconds {
            let sql = try #require(database as? any SQLDatabase)
            try await sql.raw("UPDATE im.resource_catalog SET duration_ms=\(bind: durationMilliseconds) WHERE media_id=\(bind: mediaID.uuidValue!)").run()
        }
        let scans = PostgresMediaScanStore(database: database)
        let lease = try #require(try await scans.claimPending(now: base, leaseDuration: 30, limit: 1).first)
        try await scans.complete(lease, result: .passed, now: base)
        let sender = try SendMessageService(store: PolicyAuthorizedTestWriteStore(
            database: database, controlDatabase: database,
            store: PostgresRoomWriteStore(database: database), shardID: "room-a", epoch: 0),
            capacityProfile: forwardImportTestProfile(), limits: .init(maxUTF8Bytes: 64), now: { base })
        guard case .accepted = try await sender.send(.init(roomID: roomID, actorUserID: senderID, clientMessageID: .init(uuid: UUID()), text: "resource fixture", media: [.init(mediaID: mediaID)]))
        else { throw RoomWriteStoreError.corruptPersistenceState }
    }

    internal func withForwardOwnerDatabases(mode: GroupCapacityClass, messageSessionDefaults: Bool = false,
        maxConnectionsPerEventLoop: Int = 4,
        _ operation: (any Database, any Database, any SQLDatabase, any SQLDatabase, RoomID) async throws -> Void
    ) async throws {
        guard ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1" else { return }
        let primary = try #require(ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_URL"], "disposable integration tests require the primary database URL")
        let secondary = try #require(ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_SECONDARY_DATABASE_URL"], "forward Owner tests require a separate secondary database URL")
        try #require(primary != secondary, "primary and secondary Owner databases must be distinct")
        let secondaryID = DatabaseID(string: "forward-import-target")
        try await withDatabaseTestResources { resources in
            resources.databases.use(try .postgres(url: primary, maxConnectionsPerEventLoop: maxConnectionsPerEventLoop), as: .psql, isDefault: true)
            if messageSessionDefaults {
                var configuration = try SQLPostgresConfiguration(url: secondary)
                configuration.coreConfiguration.options.additionalStartupParameters += RoomActivationSQLTimeouts.default.startupParameters
                resources.databases.use(.postgres(configuration: configuration, maxConnectionsPerEventLoop: maxConnectionsPerEventLoop), as: secondaryID)
            } else {
                resources.databases.use(try .postgres(url: secondary, maxConnectionsPerEventLoop: maxConnectionsPerEventLoop), as: secondaryID)
            }
            let sourceDB = resources.database(.psql), targetDB = resources.database(secondaryID)
            try await withFreshRoomSchema(on: sourceDB, preserveSessionTimeouts: messageSessionDefaults) { sourceSQL in
                try await withFreshRoomSchema(on: targetDB, preserveSessionTimeouts: messageSessionDefaults) { targetSQL in
                    let target = UUID()
                    try await seedRoom(capacityClass: mode, on: sourceSQL)
                    try await seedRoom(capacityClass: mode, roomID: target, shardID: "room-b", on: targetSQL)
                    try await operation(sourceDB, targetDB, sourceSQL, targetSQL, RoomID(uuid: target))
                }
            }
        }
    }

    /// Creates the alternate source layout for tests of historical audiences.
    /// Only the fixture's immutable event is replaced; the completion stays intact.
    func useMessageRowFixture(database: any Database, messageID: UUID, revision: Int) async throws {
        try await database.transaction { tx in
            let sql = try #require(tx as? any SQLDatabase)
            try await sql.raw("ALTER TABLE im.room_events DISABLE TRIGGER room_events_immutable").run()
            let row = try await sql.raw("""
                WITH removed AS (
                    DELETE FROM im.room_events e USING im.messages m
                    WHERE m.message_id=\(bind: messageID) AND e.room_id=m.room_id
                      AND e.room_sequence=m.room_sequence AND e.event_type='message.accepted'
                    RETURNING e.event_id
                )
                UPDATE im.messages AS m SET accepted_event_storage='message_row',
                    is_direct_message_row=(SELECT room_kind='direct' FROM im.rooms WHERE room_id=m.room_id),
                    accepted_event_id=coalesce((SELECT event_id FROM removed), accepted_event_id),
                    accepted_membership_revision=\(bind: revision)
                WHERE message_id=\(bind: messageID) RETURNING message_id
                """).first()
            _ = try #require(row)
            try await sql.raw("ALTER TABLE im.room_events ENABLE TRIGGER room_events_immutable").run()
        }
    }

    internal func seedRoom(
        capacityClass: GroupCapacityClass = .standard,
        roomID: UUID = roomUUID,
        shardID: String = "room-a",
        on sql: any SQLDatabase
    ) async throws {
        let seededAt = Date(timeIntervalSince1970: 1_750_000_000)
        try await sql.raw("""
            INSERT INTO im.public_user_profiles
                (user_id, public_handle, display_name, revision, created_at, updated_at)
            VALUES
                (\(bind: senderUUID), 'sender012', '发送者', 1, \(bind: seededAt), \(bind: seededAt)),
                (\(bind: memberTwoUUID), 'member015', '成员二', 1, \(bind: seededAt), \(bind: seededAt)),
                (\(bind: memberThreeUUID), 'member016', '成员三', 1, \(bind: seededAt), \(bind: seededAt))
            """).run()
        try await sql.raw("""
            INSERT INTO im.shard_admission_pools
                (room_shard_id, capacity_profile_id, lease_id, generation, valid_until, command_window_limit)
            VALUES (\(bind: shardID), 'standard', \(bind: leaseUUID), 1, \(bind: Date(timeIntervalSince1970: 1_750_000_100)), 10)
            """).run()
        try await seedAdditionalRoom(capacityClass: capacityClass, roomID: roomID, shardID: shardID, on: sql)
    }

    /// Add another room using the profiles and admission pool already installed by seedRoom.
    func seedAdditionalRoom(capacityClass: GroupCapacityClass, roomID: UUID, shardID: String, on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            INSERT INTO im.rooms
                (room_id, room_shard_id, capacity_profile_id, capacity_class)
            VALUES
                (\(bind: roomID), \(bind: shardID), 'standard', \(bind: capacityClass.rawValue))
            """).run()
        try await sql.raw("""
            INSERT INTO im.group_rooms (room_id, owner_user_id, title, created_at)
            VALUES (\(bind: roomID), \(bind: senderUUID), '集成测试群', \(bind: Date(timeIntervalSince1970: 1_750_000_000)))
            """).run()
        try await sql.raw("""
            INSERT INTO im.room_admission
                (room_id, eligible_member_count, command_window_limit, shard_lease_id, shard_lease_generation)
            VALUES (\(bind: roomID), 3, 10, \(bind: leaseUUID), 1)
            """).run()
        try await sql.raw("""
            INSERT INTO im.room_memberships (room_id, user_id, joined_revision)
            VALUES (\(bind: roomID), \(bind: senderUUID), 0)
            """).run()
        try await sql.raw("""
            INSERT INTO im.room_memberships (room_id, user_id, joined_revision)
            VALUES (\(bind: roomID), \(bind: memberTwoUUID), 0),
                   (\(bind: roomID), \(bind: memberThreeUUID), 0)
            """).run()
    }

    internal func count(_ table: String, on sql: any SQLDatabase) async throws -> Int64 {
        try #require(try await sql.raw("SELECT COUNT(*) AS value FROM \(unsafeRaw: table)").first(decoding: CountRow.self)).value
    }

    internal func directWriteArtifactCounts(
        sql: any SQLDatabase
    ) async throws -> DirectWriteArtifactCounts {
        try #require(try await sql.raw("""
            SELECT
                (SELECT COUNT(*)::bigint FROM im.messages) AS messages,
                (SELECT COUNT(*)::bigint FROM im.room_events) AS events,
                (SELECT COUNT(*)::bigint FROM im.message_projection_states) AS message_states
            """).first(decoding: DirectWriteArtifactCounts.self))
    }
}

internal struct DirectWriteArtifactCounts: Decodable, Equatable {
    let messages: Int64
    let events: Int64
    let messageStates: Int64

    enum CodingKeys: String, CodingKey {
        case messages, events
        case messageStates = "message_states"
    }
}

// Shared schema, projection, and acceptance assertions for all room-write shards.
extension PostgresRoomWriteStoreIntegrationTests {
    internal func installSchema(on sql: any SQLDatabase, schema: String = "im", preserveSessionTimeouts: Bool = false) async throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let repositoryRoot = testFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let schemaURL = repositoryRoot.appending(path: "IM/sql/schema.sql")
        let source = try String(contentsOf: schemaURL, encoding: .utf8)
            .replacingOccurrences(of: "im", with: schema)
        for statement in postgresStatements(in: source) {
            guard !statement.isEmpty, statement != "BEGIN", statement != "COMMIT" else { continue }
            if preserveSessionTimeouts && ["SET statement_timeout = 0", "SET lock_timeout = 0",
                "SET idle_in_transaction_session_timeout = 0"].contains(statement) { continue }
            try await sql.raw("\(unsafeRaw: statement)").run()
        }
    }

    internal func drainV3Projection(database: any Database) async throws {
        let worker = PostgresUserProjectionWorker(database: database, batchSize: 1_000)
        while try await worker.runOnce().claimed {
            try Task.checkCancellation()
        }
    }

    internal func currentV3ProjectionItems(
        sql: any SQLDatabase,
        userID: UserID,
        kind: String
    ) async throws -> [CurrentV3ProjectionAssertionRow] {
        guard let userUUID = UUID(uuidString: userID.rawValue) else {
            throw RoomWriteStoreError.corruptPersistenceState
        }
        return try await sql.raw("""
            SELECT version.entity_key,
                   version.payload
            FROM im.user_projection_versions AS version
            WHERE version.user_id = \(bind: userUUID)
              AND version.projection_kind = \(bind: kind)
              AND version.valid_to_sequence IS NULL
            ORDER BY version.entity_key
            """).all(decoding: CurrentV3ProjectionAssertionRow.self)
    }


    internal func scopedCount(_ schema: String, _ table: String, user: UUID, on sql: any SQLDatabase) async throws -> Int {
        let column = "user_id"
        let count = try await sql.raw("SELECT COUNT(*)::bigint AS value FROM \(unsafeRaw: schema).\(unsafeRaw: table) WHERE \(unsafeRaw: column) = \(bind: user)")
            .first(decoding: CountRow.self)?.value ?? 0
        guard let value = Int(exactly: count) else { throw RoomWriteStoreError.corruptPersistenceState }
        return value
    }

    internal func assertAllAcceptedMessagesHaveCompletions(sql: any SQLDatabase) async throws {
        let result = try #require(try await sql.raw("""
            SELECT NOT EXISTS (
                SELECT 1 FROM im.messages AS message
                LEFT JOIN im.message_send_completions AS completion
                  ON completion.room_id = message.room_id
                 AND completion.sender_user_id = message.sender_user_id
                 AND completion.client_message_id = message.client_message_id
                 AND completion.message_id = message.message_id
                 AND completion.room_sequence = message.room_sequence
                 AND completion.timeline_sequence = message.timeline_sequence
                 AND completion.created_at = message.created_at
                WHERE completion.message_id IS NULL
            ) AND NOT EXISTS (
                SELECT 1 FROM im.message_send_completions AS completion
                LEFT JOIN im.messages AS message ON message.message_id = completion.message_id
                WHERE message.message_id IS NULL
            ) AND NOT EXISTS (
                SELECT 1 FROM im.message_send_completions AS completion
                LEFT JOIN im.room_dispatch_facts AS dispatch
                  ON dispatch.event_id = completion.event_id
                 AND dispatch.message_id = completion.message_id
                 AND dispatch.room_id = completion.room_id
                 AND dispatch.room_sequence = completion.room_sequence
                 AND dispatch.membership_revision = completion.accepted_membership_revision
                 AND dispatch.sender_user_id = completion.sender_user_id
                 AND dispatch.created_at = completion.created_at
                WHERE completion.rejection_code IS NULL AND dispatch.event_id IS NULL
            ) AS exists
            """).first(decoding: ExistsRow.self))
        #expect(result.exists)
    }

    internal func assertSendCompletion(
        command: SendMessageCommand, accepted: AcceptedMessage, eventID: EventID,
        sql: any SQLDatabase
    ) async throws {
        let result = try #require(try await sql.raw("""
            SELECT EXISTS (
                SELECT 1 FROM im.message_send_completions AS completion
                WHERE room_id = \(bind: command.roomID.uuidValue!)
                  AND sender_user_id = \(bind: command.senderUserID.uuidValue!)
                  AND client_message_id = \(bind: command.clientMessageID.uuidValue!)
                  AND fingerprint_version = \(bind: Int16(command.fingerprint.version))
                  AND request_fingerprint = \(bind: command.fingerprint.digest)
                  AND message_id = \(bind: accepted.messageID.uuidValue!)
                  AND event_id = \(bind: eventID.uuidValue!)
                  AND room_sequence = \(bind: Int64(accepted.roomSequence))
                  AND timeline_sequence = \(bind: Int64(accepted.timelineSequence))
                  AND created_at = \(bind: accepted.createdAt)
                  AND group_capacity_class IS NOT DISTINCT FROM \(bind: accepted.groupCapacityClass?.rawValue)
                  AND accepted_membership_revision = \(bind: Int64(accepted.acceptedMembershipRevision ?? 0))
                  AND NOT (to_jsonb(completion) ?| ARRAY['text_body', 'rich_entities', 'media_presentations'])
            ) AS exists
            """).first(decoding: ExistsRow.self))
        #expect(result.exists)
    }

    internal func assertSQLSchemaGate(_ expected: Bool, on sql: any SQLDatabase) async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let statement = try String(contentsOf: root.appending(path: "IM/scripts/current_schema_contract.sql"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: ";"))
        let actual = try await sql.raw("SELECT (\(unsafeRaw: statement)) AS exists").first(decoding: ExistsRow.self)
        #expect(actual?.exists == expected)
    }
}

internal struct CurrentV3ProjectionAssertionRow: Decodable, Sendable {
    let entityKey: String
    let payload: Data

    enum CodingKeys: String, CodingKey {
        case entityKey = "entity_key"
        case payload
    }

    func wirePayload() -> IMPersonalSyncPayload? {
        try? IMPersonalSyncPayload(serializedBytes: payload)
    }

    func string(_ key: String) -> String? {
        guard let kind = wirePayload()?.kind else { return nil }
        switch (kind, key) {
        case (.groupCreated(let v), "title"): return v.title
        case (.groupCreated(let v), "room_id"): return try? RoomID(wireBytes: v.roomID).rawValue
        case (.groupCreated(let v), "owner_user_id"): return try? UserID(wireBytes: v.ownerUserID).rawValue
        case (.membershipChanged(let v), "title"): return v.title
        case (.membershipChanged(let v), "room_id"): return try? RoomID(wireBytes: v.roomID).rawValue
        case (.membershipChanged(let v), "target_user_id"): return try? UserID(wireBytes: v.targetUserID).rawValue
        case (.ownershipTransferred(let v), "title"): return v.title
        case (.ownershipTransferred(let v), "room_id"): return try? RoomID(wireBytes: v.roomID).rawValue
        case (.groupDissolved(let v), "title"): return v.title
        case (.groupDissolved(let v), "room_id"): return try? RoomID(wireBytes: v.roomID).rawValue
        case (.relationship(let v), "state"):
            return switch v.state {
            case .none: "none"
            case .pending: "pending"
            case .accepted: "accepted"
            case .unspecified, .UNRECOGNIZED: nil
            }
        case (.relationship(let v), "target_user_id"): return try? UserID(wireBytes: v.targetUserID).rawValue
        case (.userBlock(let v), "target_handle"): return v.hasTargetHandle ? v.targetHandle : nil
        case (.userBlock(let v), "target_user_id"): return try? UserID(wireBytes: v.targetUserID).rawValue
        case (.directRoomProfile(let v), "target_user_id"): return try? UserID(wireBytes: v.targetUserID).rawValue
        case (.directRoomProfile(let v), "public_handle"): return v.publicHandle
        case (.directRoomProfile(let v), "display_name"): return v.displayName
        case (.directRoomProfile(let v), "room_id"): return try? RoomID(wireBytes: v.roomID).rawValue
        default: return nil
        }
    }

    func bool(_ key: String) -> Bool? {
        guard let kind = wirePayload()?.kind else { return nil }
        switch (kind, key) {
        case (.userBlock(let v), "is_blocked"): return v.isBlocked
        case (.strangerMessagePermission(let v), "allows_stranger_messages"): return v.allowsStrangerMessages
        case (.userAddPermission(let v), "allows_being_added"): return v.allowsBeingAdded
        case (.liveActivityPreferences(let v), "allows_online_presence"): return v.allowsOnlinePresence
        case (.liveActivityPreferences(let v), "allows_typing_indicators"): return v.allowsTypingIndicators
        case (.readReceiptPreferences(let v), "allows_direct_read_receipts"): return v.allowsDirectReadReceipts
        case (.readReceiptPreferences(let v), "allows_group_read_receipts"): return v.allowsGroupReadReceipts
        case (.conversationState(let v), "is_pinned"): return v.isPinned
        case (.conversationState(let v), "is_archived"): return v.isArchived
        case (.directSendingCapability(let v), "can_send"): return v.canSend
        case (.directReadReceipt(let v), "is_visible"): return v.isVisible
        default: return nil
        }
    }
}
