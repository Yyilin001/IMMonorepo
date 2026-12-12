@testable import IMServerApplication
@testable import IMServerContracts
import Crypto
import FluentKit
import FluentPostgresDriver
import Foundation
import HTTPTypes
import IMActorContracts
import IMCore
import IMRealtimeProtocol
import IMServerHTTP
import PostgresNIO
@testable import IMServer
@testable import IMServerInfrastructure
import SQLKit
import SwiftProtobuf
import Synchronization
import Testing
import Vapor
import VaporTesting


@Suite("PostgreSQL room write", .serialized)
struct PostgresRoomWriteStoreIntegrationTests {


    @Test("media authorization refuses content from a membership gap even with a stale projection")
    func mediaAuthorizationFollowsTheMembershipGap() async throws {
        try await withRoomWriteSchema { resources, sql in
            let requester = UUID()
            let peer = UUID()
            let device = UUID()
            let room = UUID(uuidString: "00000000-0000-0000-0000-00000000f001")!
            let base = Date(timeIntervalSince1970: 1_750_030_000)

            // 成员区间：第 2 个修订加入、第 5 个修订离开、第 9 个修订重新加入。
            // 两个区间之间的内容对请求者从未可见。
            try await insertSummaryFixtureRoom(on: sql, room: room, kind: "group", sequence: 4,
                                               revision: 9, lastEventAt: base, createdAt: base)
            try await insertSummaryFixtureMembership(on: sql, room: room, user: requester, joined: 2, left: 5)
            try await insertSummaryFixtureMembership(on: sql, room: room, user: requester, joined: 9, left: nil)
            try await insertSummaryFixtureMembership(on: sql, room: room, user: peer, joined: 1, left: nil)
            try await sql.raw("""
                INSERT INTO im.public_user_profiles
                    (user_id, public_handle, display_name, revision, visibility_revision, created_at, updated_at)
                VALUES (\(bind: requester), 'gap_requester', '区间请求者', 1, 1, \(bind: base), \(bind: base))
                """).run()
            try await sql.raw("""
                INSERT INTO im.auth_devices (user_id, device_id, created_at, last_active_at)
                VALUES (\(bind: requester), \(bind: device), \(bind: base), \(bind: base))
                """).run()

            // 一条可见消息（接受于第 2 个修订）与一条空档期消息（接受于第 6 个修订），
            // 两条都带可用媒体。
            let visibleMessage = UUID()
            let gapMessage = UUID()
            try await insertSummaryFixtureRoomEvent(on: sql, room: room, sequence: 2, revision: 2,
                                                    message: visibleMessage, createdAt: base)
            try await insertSummaryFixtureRoomEvent(on: sql, room: room, sequence: 3, revision: 6,
                                                    message: gapMessage, createdAt: base.addingTimeInterval(1))
            var clientMessageIDByMessage: [UUID: UUID] = [:]
            for (message, sequence) in [(visibleMessage, Int64(2)), (gapMessage, Int64(3))] {
                clientMessageIDByMessage[message] = try await insertSummaryFixtureMessage(
                    on: sql, room: room, message: message, sender: peer,
                    roomSequence: sequence, timelineSequence: sequence,
                    text: "text-\(sequence)", createdAt: base,
                    storage: .roomEvent, revision: nil
                )
            }
            // 接受事实是历史可见性的权威：区间内消息在修订 2 被接受，空档期消息在修订 6 被接受。
            for (message, sequence, revision) in [(visibleMessage, Int64(2), Int64(2)), (gapMessage, Int64(3), Int64(6))] {
                let clientMessageID = try #require(clientMessageIDByMessage[message])
                try await sql.raw("""
                    INSERT INTO im.message_send_completions
                        (room_id, sender_user_id, client_message_id, fingerprint_version, request_fingerprint,
                         message_id, event_id, room_sequence, timeline_sequence, accepted_membership_revision,
                         group_capacity_class, created_at)
                    VALUES (\(bind: room), \(bind: peer), \(bind: clientMessageID), 3, \(bind: Data(repeating: 7, count: 32)),
                            \(bind: message), \(bind: UUID()), \(bind: sequence), \(bind: sequence), \(bind: revision),
                            'standard', \(bind: base))
                    """).run()
            }
            let resourceRoot = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: resourceRoot) }
            let resource = try ConcurrentMediaResourceFixture(root: resourceRoot, now: { base })
            var mediaByMessage: [UUID: UUID] = [:]
            for message in [visibleMessage, gapMessage] {
                let media = UUID()
                mediaByMessage[message] = media
                try await insertSummaryFixtureMediaObject(on: sql, media: media, owner: peer, at: base)
                try await resource.seedPlacement(mediaID: media, roomID: .init(uuid: room),
                    bytes: Data([7]), sql: sql, now: base)
                try await sql.raw("""
                    INSERT INTO im.message_media_references (message_id, media_id, ordinal, referenced_at)
                    VALUES (\(bind: message), \(bind: media), 0, \(bind: base))
                    """).run()
                // 刻意伪造一条"已投递"投影：媒体授权不得到此为止，必须再检查历史成员区间。
                let projectedPayload = try TestWirePayloads.roomAcceptedData(
                    roomID: room,
                    messageID: message,
                    senderUserID: peer,
                    mediaIDs: [media],
                    isWithdrawn: false
                )
                try await sql.raw("""
                    INSERT INTO im.user_projection_versions
                        (user_id, projection_kind, entity_key, scope_room_id, valid_from_sequence,
                         source_event_id, payload, created_at)
                    VALUES (\(bind: requester), 'message', \(bind: message.uuidString), \(bind: room), 1,
                            \(bind: UUID()), \(bind: projectedPayload), \(bind: base))
                    """).run()
            }
            let visibleMedia = try #require(mediaByMessage[visibleMessage])
            let gapMedia = try #require(mediaByMessage[gapMessage])

            // 正例：区间内的消息媒体仍可用——证明拒绝不是因为夹具整体不可用。
            #expect(try await PostgresMediaVisibilityAuthorization.isAuthorized(
                mediaID: visibleMedia, requesterUserID: requester, deviceID: device, on: sql
            ))
            // 反例：空档期的消息即便有陈旧投影也必须拒绝。
            #expect(try await PostgresMediaVisibilityAuthorization.isAuthorized(
                mediaID: gapMedia, requesterUserID: requester, deviceID: device, on: sql
            ) == false)

            // 同一条可见性结论必须与房间日志读取一致：空档期事件不出现。
            let log = try await PostgresGroupEventLogStore(database: resources.database(.psql))
                .pull(roomID: RoomID(uuid: room), actorUserID: UserID(uuid: requester), afterRoomSequence: 0, pageSize: 10)
            #expect(log.events.map(\.roomSequence) == [2])
            // 摘要预览同样不得泄漏空档期内容。
            let summaries = try await PostgresRoomLatestVisibleStore(database: resources.database(.psql))
                .latestVisible(roomIDs: [RoomID(uuid: room)], actorUserID: UserID(uuid: requester))
            guard case .snapshot(let summary) = summaries[RoomID(uuid: room)] else {
                Issue.record("authorized latest-visible result missing")
                throw RoomWriteStoreError.corruptPersistenceState
            }
            #expect(summary.latest?.id == MessageID(uuid: visibleMessage))
        }
    }

    func assertRetiredDirectAuthorizationSchemaAbsent(on sql: any SQLDatabase) async throws {
        for name in ["direct_authorization_intents", "direct_authorization_receipts",
                     "direct_authorization_intents_pkey", "direct_authorization_receipts_pkey",
                     "direct_authorization_held_sender_idx", "direct_authorization_held_recipient_idx"] {
            #expect(try await count("pg_catalog.pg_class WHERE oid = to_regclass('im." + name + "')", on: sql) == 0)
        }
        #expect(try await count("pg_catalog.pg_proc WHERE pronamespace=to_regnamespace('im') AND proname IN ('guard_direct_authorization_intent','reject_direct_authorization_receipt_mutation')", on: sql) == 0)
    }

    @Test("current startup requires room state without requiring retired authorization tables")
    func schemaReadinessDoesNotRequireRetiredAuthorizationTables() async throws {
        try await withSeededRoom { database, sql in
            try await SchemaReadiness.verify(database: database)
            try await assertRetiredDirectAuthorizationSchemaAbsent(on: sql)
            try await SchemaReadiness.verify(database: database)
            try await sql.raw("ALTER TABLE im.rooms RENAME TO missing_required_rooms").run()
            await #expect(throws: SchemaReadinessError.unavailableTable("im.rooms")) {
                try await SchemaReadiness.verify(database: database)
            }
        }
    }

    @Test("startup rejects obsolete room and completion delivery selectors", arguments: ["rooms", "message_send_completions"])
    func schemaReadinessRejectsDeliverySelectors(_ table: String) async throws {
        try await withSeededRoom { database, sql in
            try await SchemaReadiness.verify(database: database)
            try await assertSQLSchemaGate(true, on: sql)
            try await sql.raw("ALTER TABLE im.\(ident: table) ADD COLUMN delivery_authority text").run()
            await #expect(throws: SchemaReadinessError.self) {
                try await SchemaReadiness.verify(database: database)
            }
            try await assertSQLSchemaGate(false, on: sql)
        }
    }

    @Test("startup rejects obsolete admission budget columns",
          arguments: ["room_admission"],
          ["fanout_window_limit", "fanout_window_used", "max_outstanding_fanout_units",
           "outstanding_fanout_units", "max_outstanding_plans", "outstanding_plans"])
    func schemaReadinessRejectsFanoutBudgets(_ table: String, _ column: String) async throws {
        try await withSeededRoom { database, sql in
            try await SchemaReadiness.verify(database: database)
            try await assertSQLSchemaGate(true, on: sql)
            try await sql.raw("ALTER TABLE im.\(ident: table) ADD COLUMN \(ident: column) bigint").run()
            await #expect(throws: SchemaReadinessError.self) {
                try await SchemaReadiness.verify(database: database)
            }
            try await assertSQLSchemaGate(false, on: sql)
        }
    }

    @Test("public sends use room logs for every room kind",
          arguments: ["standard", "hybrid", "direct"])
    func allPublicSendsUseRoomLog(_ kind: String) async throws {
        try await withSeededRoom(kind == "hybrid" ? .large : .standard) { database, sql in
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            let profile = try forwardImportTestProfile()
            var destination = roomID
            if kind.hasPrefix("direct") {
                let room = try await DirectRoomOperationTestFixture(database: database, capacityProfile: profile,
                    roomShardID: "room-a", now: { now }).openedIdentity(actorUserID: senderID,
                        operationID: .init(uuid: UUID()), targetUserID: .init(uuid: memberTwoUUID),
                        firstSubmissionDeadlineMilliseconds: DirectRoomOperationTestFixture.deadline(now))
                destination = room.roomID
            }
            let service = try SendMessageService(store: PolicyAuthorizedTestWriteStore(database: database, controlDatabase: database,
                store: PostgresRoomWriteStore(database: database,
                strangerMessagePolicy: .init(maximumMessagesPerWindow: 10, window: 86_400), contentReviewMode: .disabled), shardID: "room-a", epoch: 0), capacityProfile: profile, limits: .init(maxUTF8Bytes: 128), now: { now })
            // A first direct send may publish a private capability change;
            // public content must never add a personal message copy.
            let initialUserRows = try await count("im.user_sync_log WHERE projection_kind NOT IN ('direct_sending_capability', 'direct_room_profile')", on: sql)
            for rich in [false, true] {
                let request = try AuthenticatedSendMessage(roomID: destination, actorUserID: senderID,
                    clientMessageID: .init(uuid: UUID()), text: rich ? "Rich mention" : "Plain message",
                    mentions: rich ? [.user(.init(uuid: memberTwoUUID))] : [])
                guard case .accepted(let message) = try await service.send(request) else { throw CancellationError() }

                #expect(try await service.send(request) == .idempotent(message.receipt))
                let page = try await PostgresGroupEventLogStore(database: database).pull(
                    roomID: destination, actorUserID: .init(uuid: memberTwoUUID), afterRoomSequence: message.roomSequence - 1, pageSize: 10)
                #expect(page.events.map(\.roomSequence).contains(message.roomSequence))
            }
            for table in ["fanout_plans", "fanout_plan_targets", "fanout_deliveries", "fanout_completion_units", "room_outbox", "consumer_inbox", "fanout_sync_payloads"] {
                #expect(try await sql.raw("SELECT to_regclass(\(bind: "im." + table)) IS NULL AS exists").first(decoding: ExistsRow.self)?.exists == true)
            }
            #expect(try await count("im.user_sync_log WHERE projection_kind NOT IN ('direct_sending_capability', 'direct_room_profile')", on: sql) == initialUserRows)
            #expect(try await count("im.message_send_completions", on: sql) == 2)
        }
    }

    @Test("room activity time tracks sequence advances and ignores unrelated updates")
    func roomActivityTimestampTracksSequenceAdvances() async throws {
        try await withRoomWriteSchema { _, sql in
            let room = UUID()
            let base = Date(timeIntervalSince1970: 1_750_000_000)
            try await sql.raw("""
                INSERT INTO im.rooms
                    (room_id, room_kind, room_shard_id, room_sequence,
                     membership_revision, capacity_profile_id, created_at, last_event_at)
                VALUES (\(bind: room), 'group', 'room-a', 0, 1, 'standard', \(bind: base), \(bind: base))
                """).run()
            // Membership-only changes must not make a room look recently active;
            // conversation ordering depends on this remaining precise.
            try await sql.raw("UPDATE im.rooms SET membership_revision = 2 WHERE room_id = \(bind: room)").run()
            #expect(try await sql.raw("""
                SELECT (last_event_at = \(bind: base)) AS exists
                FROM im.rooms WHERE room_id = \(bind: room)
                """).first(decoding: ExistsRow.self)?.exists == true)
            // Advancing the room sequence is the single activity signal, no
            // matter which physical table carries the event.
            try await sql.raw("UPDATE im.rooms SET room_sequence = 1 WHERE room_id = \(bind: room)").run()
            #expect(try await sql.raw("""
                SELECT (last_event_at > \(bind: base)) AS exists
                FROM im.rooms WHERE room_id = \(bind: room)
                """).first(decoding: ExistsRow.self)?.exists == true)
        }
    }







    @Test("a newly created standard group recovers accepted content from its room log")
    func newStandardGroupUsesRoomLog() async throws {
        try await withSeededRoom { database, sql in
            let base = Date(timeIntervalSince1970: 1_750_000_000)
            let profile = try forwardImportTestProfile()
            let service = SendMessageService(
                store: PolicyAuthorizedTestWriteStore(database: database, controlDatabase: database,
                    store: PostgresRoomWriteStore(database: database), shardID: "room-a", epoch: 0),
                capacityProfile: profile,
                limits: try .init(maxUTF8Bytes: 128),
                now: { base }
            )
            func makeStandardGroup(title: String) async throws -> RoomID {
                try await createCurrentGroup(database: database, title: title, capacity: .standard,
                    members: [.init(uuid: memberTwoUUID)], profile: profile, now: base)
            }
            func message(_ room: RoomID, clientID: String) throws -> AuthenticatedSendMessage {
                try .init(
                    roomID: room, actorUserID: senderID,
                    clientMessageID: try .init(clientID), text: "群消息"
                )
            }

            let logRoom = try await makeStandardGroup(title: "Room-log group")
            guard case .accepted(let logMessage) = try await service.send(message(logRoom, clientID: "00000000-0000-0000-0000-00000000d102")) else {
                Issue.record("expected the room-log message to be accepted")
                return
            }
            // 权威副本确实可恢复：按房间游标拉取能看到这条消息。
            let page = try await PostgresGroupEventLogStore(database: database)
                .pull(roomID: logRoom, actorUserID: senderID, afterRoomSequence: 0, pageSize: 10)
            #expect(page.events.map(\.roomSequence).contains(logMessage.roomSequence))
        }
    }

    @Test("a mention in a room-log room becomes a push notification, not a per-user delivery")
    func mentionInRoomLogRoomBecomesPushNotification() async throws {
        try await withSeededRoom(.large) { database, sql in
            // 必须落在夹具预置的分片租约窗口内，否则群创建会被准入拒绝。
            let base = Date(timeIntervalSince1970: 1_750_000_000)
            // 夹具已为该用户提供公开身份；提及授权还要求他是房间成员。
            let mentioned = memberTwoUUID
            let secondDevice = UUID()
            let revokedDevice = UUID()
            for (device, revokedAt) in [(secondDevice, nil), (revokedDevice, base.addingTimeInterval(-60))] as [(UUID, Date?)] {
                try await sql.raw("""
                    INSERT INTO im.auth_devices (user_id, device_id, created_at, last_active_at, revoked_at)
                    VALUES (\(bind: mentioned), \(bind: device), \(bind: base), \(bind: base), \(bind: revokedAt))
                    """).run()
            }

            let payload = try groupCreationCapacityTestProfile()
            // 被 @ 的人必须是房间成员，否则提及授权会先拒绝。
            let room = try await createCurrentGroup(database: database, title: "Mention room", capacity: .large,
                members: [.init(uuid: mentioned)], profile: payload, now: base)
            // 群创建本身会给初始成员建一次投递；这里只关心提及带来的增量。
            let service = SendMessageService(
                store: PolicyAuthorizedTestWriteStore(database: database, controlDatabase: database,
                    store: PostgresRoomWriteStore(database: database), shardID: "room-a", epoch: 0),
                capacityProfile: payload,
                limits: try .init(maxUTF8Bytes: 512),
                now: { base }
            )
            func message(clientID: String) throws -> AuthenticatedSendMessage {
                try .init(
                    roomID: room, actorUserID: senderID,
                    clientMessageID: try .init(clientID), text: "@被点名的人",
                    mentions: [.user(try .init(mentioned.uuidString))]
                )
            }

            // Both messages retain one source dispatch fact. APNs configuration
            // does not participate in acceptance or duplicate the old mention path.
            for clientID in ["00000000-0000-0000-0000-00000000c101", "00000000-0000-0000-0000-00000000c102"] {
                guard case .accepted = try await service.send(message(clientID: clientID)) else {
                    Issue.record("expected the mention to be accepted"); return
                }
            }
            #expect(try await sql.raw("SELECT count(*)::bigint AS value FROM im.room_dispatch_facts WHERE message_id IS NOT NULL AND \(bind: mentioned)=ANY(mentioned_user_ids)").first(decoding: CountRow.self)?.value == 2)
            // 提及内容仍可按房间游标恢复：权威副本没有因为通知路径而改变。
            let page = try await PostgresGroupEventLogStore(database: database)
                .pull(roomID: room, actorUserID: senderID, afterRoomSequence: 0, pageSize: 10)
            #expect(page.events.count == 3)
        }
    }

    @Test("room projections carry capacity classes without a delivery selector")
    func roomProjectionsDeclareCapacityClass() async throws {
        try await withSeededRoom { database, sql in
            let base = Date(timeIntervalSince1970: 1_750_000_000)
            let profile = try groupCreationCapacityTestProfile()
            for mode in [GroupCapacityClass.standard, .large] {
                let newRoom = try await createCurrentGroup(database: database, title: "Capacity \(mode.rawValue)", capacity: mode,
                    members: [.init(uuid: memberTwoUUID)], profile: profile, now: base)
                let room = try #require(newRoom.uuidValue)
                struct RoomCreatedPayloadRow: Decodable { let payload: Data }
                let eventRow = try #require(try await sql.raw("""
                    SELECT payload FROM im.room_events
                    WHERE room_id = \(bind: room) AND event_type = 'room.created'
                    """).first(decoding: RoomCreatedPayloadRow.self))
                let createdPayload = try IMRoomEventPayload(serializedBytes: eventRow.payload).groupCreated
                let expectedCapacity: IMGroupCapacityClass = mode == .large ? .large : .standard
                #expect(createdPayload.capacityClass == expectedCapacity)
                #expect(createdPayload.unknownFields.data.isEmpty)
            }
        }
    }

    @Test("Adding the 501st member promotes a standard group to large one-way and rejects above 100,000")
    func adding501stMemberPromotesStandardGroupToLarge() async throws {
        try await withSeededRoom(.standard) { _, sql in
            let base = Date(timeIntervalSince1970: 1_750_000_000)
            let joinerUUID = UUID()
            let overflowUUID = UUID()
            try await sql.raw("""
                UPDATE im.room_memberships SET role = 'owner'
                WHERE room_id = \(bind: roomUUID) AND user_id = \(bind: senderUUID)
                """).run()
            try await sql.raw("""
                UPDATE im.room_admission
                SET eligible_member_count = \(bind: GroupCapacityPolicy.standardMaximumMembers)
                WHERE room_id = \(bind: roomUUID)
                """).run()
            try await sql.raw("""
                INSERT INTO im.public_user_profiles
                    (user_id, public_handle, display_name, revision, created_at, updated_at)
                VALUES
                    (\(bind: joinerUUID), 'joiner501', '第501人', 1, \(bind: base), \(bind: base)),
                    (\(bind: overflowUUID), 'overflow100001', '超限成员', 1, \(bind: base), \(bind: base))
                """).run()

            let profile = try CapacityProfile(
                id: "standard",
                limits: .init(
                    maxEligibleMembers: GroupCapacityPolicy.largeMaximumMembers,
                    maxCommandsPerWindow: 10,
                    retryAfterSeconds: 3
                )
            )
            let addEventID = EventID(uuid: UUID())
            let addCommand = try ChangeRoomMembershipCommand(
                roomID: roomID,
                actorUserID: senderID,
                operationID: .init(uuid: UUID()),
                targetUserID: .init(uuid: joinerUUID),
                action: .add,
                expectedMembershipRevision: 0
            )
            let addOutcome = try await PostgresRoomMembershipStore.change(
                in: sql,
                command: addCommand,
                capacityProfile: profile,
                eventID: addEventID,
                now: base.addingTimeInterval(1)
            )
            guard case .changed(let added) = addOutcome else {
                Issue.record("Expected .changed when promoting standard group to large, got \(addOutcome)")
                return
            }
            #expect(added.membershipRevision == 1)

            struct StringRow: Decodable { let value: String }
            struct PayloadRow: Decodable { let payload: Data }
            let storedCapacity = try await sql.raw("""
                SELECT capacity_class AS value FROM im.rooms WHERE room_id = \(bind: roomUUID)
                """).first(decoding: StringRow.self)?.value
            #expect(storedCapacity == "large")
            let eligibleCount = try await sql.raw("""
                SELECT eligible_member_count AS value FROM im.room_admission WHERE room_id = \(bind: roomUUID)
                """).first(decoding: CountRow.self)?.value
            #expect(eligibleCount == Int64(GroupCapacityPolicy.standardMaximumMembers + 1))

            let addEventUUID = try #require(addEventID.uuidValue)
            let roomEventRow = try #require(try await sql.raw("""
                SELECT payload FROM im.room_events WHERE event_id = \(bind: addEventUUID)
                """).first(decoding: PayloadRow.self))
            let roomMembershipWire = try IMRoomEventPayload(serializedBytes: roomEventRow.payload).membershipChanged
            #expect(roomMembershipWire.capacityClass == .large)

            let outboxRow = try #require(try await sql.raw("""
                SELECT payload FROM im.user_state_event_outbox
                WHERE source_event_id = \(bind: addEventUUID) AND user_id = \(bind: joinerUUID)
                """).first(decoding: PayloadRow.self))
            let personalMembershipWire = try IMPersonalSyncPayload(serializedBytes: outboxRow.payload).membershipChanged
            #expect(personalMembershipWire.capacityClass == .large)

            // Removing the member drops count back to 500, but capacity_class stays 'large' (one-way).
            let removeCommand = try ChangeRoomMembershipCommand(
                roomID: roomID,
                actorUserID: senderID,
                operationID: .init(uuid: UUID()),
                targetUserID: .init(uuid: joinerUUID),
                action: .remove,
                expectedMembershipRevision: 1
            )
            let removeOutcome = try await PostgresRoomMembershipStore.change(
                in: sql,
                command: removeCommand,
                capacityProfile: profile,
                eventID: .init(uuid: UUID()),
                now: base.addingTimeInterval(2)
            )
            guard case .changed = removeOutcome else {
                Issue.record("Expected .changed when removing member from promoted large group, got \(removeOutcome)")
                return
            }
            let capacityAfterRemove = try await sql.raw("""
                SELECT capacity_class AS value FROM im.rooms WHERE room_id = \(bind: roomUUID)
                """).first(decoding: StringRow.self)?.value
            #expect(capacityAfterRemove == "large")

            // Exceeding 100,000 members still returns .memberLimitReached.
            try await sql.raw("""
                UPDATE im.room_admission
                SET eligible_member_count = \(bind: GroupCapacityPolicy.largeMaximumMembers)
                WHERE room_id = \(bind: roomUUID)
                """).run()
            let overflowCommand = try ChangeRoomMembershipCommand(
                roomID: roomID,
                actorUserID: senderID,
                operationID: .init(uuid: UUID()),
                targetUserID: .init(uuid: overflowUUID),
                action: .add,
                expectedMembershipRevision: 2
            )
            let overflowOutcome = try await PostgresRoomMembershipStore.change(
                in: sql,
                command: overflowCommand,
                capacityProfile: profile,
                eventID: .init(uuid: UUID()),
                now: base.addingTimeInterval(3)
            )
            #expect(overflowOutcome == .memberLimitReached)
        }
    }

    private func groupCreationCapacityTestProfile() throws -> CapacityProfile {
        try .init(id: "standard", limits: .init(
            maxEligibleMembers: GroupCapacityPolicy.standardMaximumMembers + 1,
            maxCommandsPerWindow: 10, retryAfterSeconds: 3))
    }

    private func createCurrentGroup(database: any Database, title: String, capacity: GroupCapacityClass,
                                    members: [UserID], profile: CapacityProfile, now: Date) async throws -> RoomID {
        var audience = members
        if capacity == .large {
            // Large capacity is derived from an actual audience above 5,000;
            // a two-member request cannot select this class in the current contract.
            let fillerCount = max(0, GroupCapacityPolicy.standardMaximumMembers - audience.count)
            let fillers = (0..<fillerCount).map { _ in UUID() }
            if !fillers.isEmpty {
                let sql = try #require(database as? any SQLDatabase)
                let encoded = String(decoding: try JSONEncoder().encode(fillers), as: UTF8.self)
                try await sql.raw("""
                    INSERT INTO im.public_user_profiles
                        (user_id, public_handle, display_name, revision, visibility_revision, created_at, updated_at)
                    SELECT value::uuid, lower(replace(value, '-', '')), 'Capacity member',
                           1, 1, \(bind: now), \(bind: now)
                    FROM jsonb_array_elements_text(\(bind: encoded)::jsonb)
                    """).run()
                audience.append(contentsOf: fillers.map { UserID(uuid: $0) })
            }
        }
        let canonical = try GroupCreationAudience.canonical(audience, actorUserID: senderID)
        let intent = try GroupCreationIntent(identity: .init(accountID: senderID, scope: .account(senderID),
            operation: .groupRoom(.init(uuid: UUID()))), title: title, capacityClass: capacity,
            initialMemberCount: canonical.count, audienceDigest: GroupCreationAudience.digest(canonical),
            firstSubmissionDeadlineMilliseconds: DirectRoomOperationTestFixture.deadline(now))
        let fixture = try GroupCreationOperationTestFixture(control: database, owner: database,
            shardID: "room-a", capacityProfile: profile, now: { now })
        return try await fixture.create(intent: intent, canonicalMembers: canonical, now: now).roomID
    }

    @Test("Group creation initializes every initial member's read watermark at the room head")
    func groupCreationInitializesMemberReadWatermarks() async throws {
        try await withSeededRoom { database, sql in
            let base = Date(timeIntervalSince1970: 1_750_000_000)
            let profile = try forwardImportTestProfile()
            let newRoom = try await createCurrentGroup(database: database, title: "Watermark group", capacity: .standard,
                members: [.init(uuid: memberTwoUUID)], profile: profile, now: base)
            let room = try #require(newRoom.uuidValue)
            // The room head after creation is the room.created event at
            // sequence 1. Every initial member must already have read it,
            // otherwise a brand-new group opens with one unread event.
            #expect(try await sql.raw("""
                SELECT COUNT(*) AS value FROM im.room_read_receipts
                WHERE room_id = \(bind: room) AND read_through_room_sequence = 1
                """).first(decoding: CountRow.self)?.value == 2)
        }
    }

    @Test("Joined-member read watermark follows the room head without ever moving backwards")
    func joinedMemberReadWatermarkSemantics() async throws {
        try await withSeededRoom { _, sql in
            let base = Date(timeIntervalSince1970: 1_750_000_000)
            let joiner = UUID()
            try await sql.raw("UPDATE im.rooms SET room_sequence = 7 WHERE room_id = \(bind: roomUUID)").run()
            try await initializeJoinedMemberReadWatermark(
                roomID: roomUUID, userID: joiner, now: base, sql: sql
            )
            #expect(try await sql.raw("""
                SELECT read_through_room_sequence AS value FROM im.room_read_receipts
                WHERE room_id = \(bind: roomUUID) AND user_id = \(bind: joiner)
                """).first(decoding: CountRow.self)?.value == 7)
            // A later join must never lower a watermark that already advanced
            // past the current head (for example after a delayed replay).
            try await sql.raw("UPDATE im.rooms SET room_sequence = 3 WHERE room_id = \(bind: roomUUID)").run()
            try await initializeJoinedMemberReadWatermark(
                roomID: roomUUID, userID: joiner, now: base.addingTimeInterval(60), sql: sql
            )
            #expect(try await sql.raw("""
                SELECT read_through_room_sequence AS value FROM im.room_read_receipts
                WHERE room_id = \(bind: roomUUID) AND user_id = \(bind: joiner)
                """).first(decoding: CountRow.self)?.value == 7)
            // An empty room carries no content to mark as read, and a
            // zero watermark cannot be persisted, so no row may appear.
            let emptyRoom = UUID(), emptyJoiner = UUID()
            try await sql.raw("""
                INSERT INTO im.rooms (room_id, room_kind, room_shard_id, room_sequence, membership_revision, capacity_profile_id, created_at)
                VALUES (\(bind: emptyRoom), 'direct', 'room-a', 0, 1, 'standard', \(bind: base))
                """).run()
            try await initializeJoinedMemberReadWatermark(
                roomID: emptyRoom, userID: emptyJoiner, now: base, sql: sql
            )
            #expect(try await sql.raw("""
                SELECT COUNT(*) AS value FROM im.room_read_receipts WHERE room_id = \(bind: emptyRoom)
                """).first(decoding: CountRow.self)?.value == 0)
        }
    }

    @Test("An unrepresentable lockout preserves the prior budget and audit, then recovers with a valid duration")
    func passwordLockoutPrecisionRollback() async throws {
        try await withSeededRoom { database, sql in
            let device = DeviceID(uuid: UUID())
            let limiter = PostgresPasswordLoginAttemptLimiter(database: database,
                policy: try .init(maximumFailures: 2, window: 60, lockout: 1e-12))
            try await limiter.recordRejectedAttempt(accountHandle: "precision-budget", userID: nil, deviceID: device)
            func snapshot() async throws -> String {
                try #require(try await sql.raw("""
                    SELECT jsonb_build_object(
                        'budget', (SELECT to_jsonb(b) FROM im.account_password_login_rate_limits b
                                   WHERE account_handle = 'precision-budget'),
                        'audits', (SELECT jsonb_agg(to_jsonb(a) ORDER BY event_id)
                                   FROM im.account_password_authentication_audit a
                                   WHERE device_id = \(bind: device.uuidValue!)))::text AS value
                    """).first(decoding: StringValueRow.self)).value
            }
            let before = try await snapshot()
            await #expect(throws: PasswordLoginRateLimitError.unavailable) {
                try await limiter.recordRejectedAttempt(accountHandle: "precision-budget", userID: nil, deviceID: device)
            }
            #expect(try await snapshot() == before)
            let corrected = PostgresPasswordLoginAttemptLimiter(database: database,
                policy: try .init(maximumFailures: 2, window: 60, lockout: 0.5))
            try await corrected.recordRejectedAttempt(accountHandle: "precision-budget", userID: nil, deviceID: device)
            #expect(try await sql.raw("""
                SELECT 1 FROM im.account_password_login_rate_limits
                WHERE account_handle = 'precision-budget' AND failure_count = 2
                  AND blocked_until > updated_at
                  AND blocked_until - updated_at BETWEEN INTERVAL '0.499999 seconds' AND INTERVAL '0.500001 seconds'
                  AND (SELECT count(*) FROM im.account_password_authentication_audit
                       WHERE device_id = \(bind: device.uuidValue!)) = 2
                """).first() != nil)
        }
    }

    @Test("Failure-accounting timestamps are sampled after the handle lock is acquired", arguments: [false, true])
    func passwordBudgetClockAfterLock(success: Bool) async throws {
        try await withSeededRoom { database, sql in
            let handle = "clock-after-lock"
            let user = UserID(uuid: UUID()), device = DeviceID(uuid: UUID())
            let limiter = PostgresPasswordLoginAttemptLimiter(database: database,
                policy: try .init(maximumFailures: 1, window: 60, lockout: 60))
            let gate = PostgreSQLTransactionGate()
            let blocker = Task {
                try await database.transaction { transaction in
                    guard let lockedSQL = transaction as? any SQLDatabase else {
                        throw PasswordLoginRateLimitError.unavailable
                    }
                    try await lockPasswordAttempts(lockedSQL, handle: handle)
                    await gate.holdTransaction()
                }
            }
            await gate.waitUntilHeld()
            let pending = Task {
                if success {
                    try await limiter.recordSuccessfulAttempt(accountHandle: handle, userID: user, deviceID: device)
                } else {
                    try await limiter.recordRejectedAttempt(accountHandle: handle, userID: nil, deviceID: device)
                }
            }
            struct ObservedClock: Decodable { let value: PersistenceTimestamp }
            let releaseBoundary: PersistenceTimestamp
            do {
                try await waitForAdvisoryWaiters(1, on: sql)
                // No timed sleep: the worker is already waiting in its
                // transaction, and this native timestamp precedes release.
                releaseBoundary = try #require(try await sql.raw("SELECT clock_timestamp() AS value")
                    .first(decoding: ObservedClock.self)).value
            } catch {
                pending.cancel()
                await gate.releaseTransaction()
                _ = try? await blocker.value
                _ = try? await pending.value
                throw error
            }
            await gate.releaseTransaction()
            try await blocker.value
            try await pending.value
            let outcome = success ? "assertion_succeeded" : "assertion_rejected"
            #expect(try await sql.raw("""
                SELECT 1 FROM im.account_password_authentication_audit
                WHERE device_id = \(bind: device.uuidValue!) AND outcome = \(bind: outcome)
                  AND occurred_at >= \(bind: releaseBoundary)
                """).first() != nil)
            if success {
                #expect(try await limiter.blockedRetryAfterSeconds(accountHandle: handle) == nil)
            } else {
                #expect(try await sql.raw("""
                    SELECT 1 FROM im.account_password_login_rate_limits
                    WHERE account_handle = \(bind: handle) AND failure_count = 1
                      AND window_started_at >= \(bind: releaseBoundary)
                      AND updated_at >= \(bind: releaseBoundary)
                      AND blocked_until >= \(bind: releaseBoundary)::timestamptz + INTERVAL '60 seconds'
                    """).first() != nil)
            }
        }
    }

    @Test("Registration budget counts survive a clock rollback without moving the window or violating its timestamp constraint",
          arguments: 0..<5)
    func registrationBudgetRollbackKeepsWindow(clock: Int) async throws {
        try await withSeededRoom { database, _ in
            try await database.transaction { transaction in
                let sql = try #require(transaction as? any SQLDatabase)
                let instants: [Double] = [1_750_000_000, 1_750_000_000.1234567, 946_684_800.1234567,
                    9_224_318_016_000 - 30, -210_866_803_200 + 1000]
                let now = Date(timeIntervalSince1970: instants[clock]), user = UUID()
                let budget = PostgresDeviceRegistrationBudget(policy: try .init(maximumActiveDevices: 8, maximumNewDevicesPerWindow: 3, window: 60.5))
                try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind: "account-state:" + user.uuidString), 0))").run()
                try await budget.recordSuccess(sql, userID: user, now: now)
                let earlier = now.addingTimeInterval(-1)
                for expectedCount in 2...3 {
                    #expect(try await budget.retryAfter(sql, userID: user, now: earlier) == nil)
                    try await budget.recordSuccess(sql, userID: user, now: earlier)
                    #expect(try await sql.raw("SELECT COUNT(*) AS value FROM im.device_registration_rate_limits WHERE user_id = \(bind: user) AND successful_registrations = \(bind: expectedCount) AND window_started_at = \(bind: now) AND updated_at = \(bind: now)").first(decoding: CountRow.self)?.value == 1)
                }
                #expect(try await budget.retryAfter(sql, userID: user, now: earlier) == 61)
                #expect(try await budget.retryAfter(sql, userID: user, now: now) == 61)
            }
        }
    }

    @Test("Fractional registration windows retain every successful registration until the full window ends",
          arguments: 0..<5)
    func registrationBudgetFractionalWindow(clock: Int) async throws {
        try await withSeededRoom { database, _ in
            try await database.transaction { transaction in
                let sql = try #require(transaction as? any SQLDatabase)
                let instants: [Double] = [1_750_000_000, 1_750_000_000.1234567, 946_684_800.1234567,
                    9_224_318_016_000 - 1000, -210_866_803_200 + 1000]
                let now = Date(timeIntervalSince1970: instants[clock]), user = UUID()
                let budget = PostgresDeviceRegistrationBudget(policy: try .init(maximumActiveDevices: 8, maximumNewDevicesPerWindow: 4, window: 60.5))
                try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind: "account-state:" + user.uuidString), 0))").run()
                #expect(try await budget.retryAfter(sql, userID: user, now: now) == nil)
                try await budget.recordSuccess(sql, userID: user, now: now)
                let later = now.addingTimeInterval(60.25)
                for expectedCount in 2...4 {
                    #expect(try await budget.retryAfter(sql, userID: user, now: later) == nil)
                    try await budget.recordSuccess(sql, userID: user, now: later)
                    #expect(try await sql.raw("SELECT COUNT(*) AS value FROM im.device_registration_rate_limits WHERE user_id = \(bind: user) AND successful_registrations = \(bind: expectedCount) AND window_started_at = \(bind: now)").first(decoding: CountRow.self)?.value == 1)
                }
                #expect(try await budget.retryAfter(sql, userID: user, now: later) == 1)
                let resumed = now.addingTimeInterval(61)
                #expect(try await budget.retryAfter(sql, userID: user, now: resumed) == nil)
                try await budget.recordSuccess(sql, userID: user, now: resumed)
                #expect(try await sql.raw("SELECT COUNT(*) AS value FROM im.device_registration_rate_limits WHERE user_id = \(bind: user) AND successful_registrations = 1 AND window_started_at = \(bind: resumed)").first(decoding: CountRow.self)?.value == 1)
            }
        }
    }

    @Test("Registration budget retry hints and successful-window resets use one native cutoff",
          arguments: 0..<5, [-1, 0, 1])
    func registrationBudgetRetryPrecision(clock: Int, microseconds: Int64) async throws {
        try await withSeededRoom { database, _ in
            try await database.transaction { transaction in
                let sql = try #require(transaction as? any SQLDatabase)
                let instants: [Double] = [1_750_000_000, 1_750_000_000.1234567, 946_684_800.1234567,
                    9_224_318_016_000 - 1000, -210_866_803_200 + 1000]
                let now = Date(timeIntervalSince1970: instants[clock]), user = UUID()
                let window: Double = 60.5
                let budget = PostgresDeviceRegistrationBudget(policy: try .init(maximumActiveDevices: 8, maximumNewDevicesPerWindow: 4, window: window))
                let cutoff = try #require(postgresPastTimestamp(now: now, interval: window))
                try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind: "account-state:" + user.uuidString), 0))").run()
                try await sql.raw("INSERT INTO im.device_registration_rate_limits(user_id, window_started_at, successful_registrations, updated_at) VALUES (\(bind: user), \(bind: cutoff)::timestamptz + INTERVAL '1 second' + \(bind: microseconds) * INTERVAL '1 microsecond', 4, \(bind: now))").run()
                func snapshot() async throws -> String {
                    try #require(try await sql.raw("SELECT to_jsonb(r)::text AS value FROM im.device_registration_rate_limits r WHERE user_id = \(bind: user)").first(decoding: StringValueRow.self)).value
                }
                let before = try await snapshot()
                var expectedRetry: Int?
                for seconds in 1...61 {
                    let candidate = try #require(postgresPastTimestamp(now: now.addingTimeInterval(Double(seconds)), interval: window))
                    if try await sql.raw("SELECT COUNT(*) AS value FROM im.device_registration_rate_limits WHERE user_id = \(bind: user) AND window_started_at <= \(bind: candidate)").first(decoding: CountRow.self)?.value == 1 {
                        expectedRetry = seconds; break
                    }
                }
                let expected = try #require(expectedRetry)
                #expect(try await budget.retryAfter(sql, userID: user, now: now) == expected)
                #expect(try await snapshot() == before)
                let resumed = now.addingTimeInterval(Double(expected))
                #expect(try await budget.retryAfter(sql, userID: user, now: resumed) == nil)
                try await budget.recordSuccess(sql, userID: user, now: resumed)
                #expect(try await sql.raw("SELECT COUNT(*) AS value FROM im.device_registration_rate_limits WHERE user_id = \(bind: user) AND successful_registrations = 1 AND window_started_at = \(bind: resumed)").first(decoding: CountRow.self)?.value == 1)
            }
        }
    }

    @Test("Invalid registration budget clocks preserve rows and recover without invoking credential issuance",
          arguments: [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude, -.greatestFiniteMagnitude,
              1e14, -1e14, -210_866_803_200 + 30])
    func registrationBudgetInvalidClock(seconds: Double) async throws {
        try await withSeededRoom { database, _ in
            try await database.transaction { transaction in
                let sql = try #require(transaction as? any SQLDatabase)
                let now = Date(timeIntervalSince1970: 1_750_000_000), user = UUID()
                let budget = PostgresDeviceRegistrationBudget(policy: try .init(maximumActiveDevices: 8, maximumNewDevicesPerWindow: 4, window: 60.5))
                try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind: "account-state:" + user.uuidString), 0))").run()
                try await budget.recordSuccess(sql, userID: user, now: now)
                let before = try #require(try await sql.raw("SELECT to_jsonb(r)::text AS value FROM im.device_registration_rate_limits r WHERE user_id = \(bind: user)").first(decoding: StringValueRow.self)).value
                let invalid = Date(timeIntervalSince1970: seconds)
                await #expect(throws: DeviceCredentialServiceError.unavailable) {
                    try await budget.retryAfter(sql, userID: user, now: invalid)
                }
                await #expect(throws: DeviceCredentialServiceError.unavailable) {
                    try await budget.recordSuccess(sql, userID: user, now: invalid)
                }
                #expect(try await sql.raw("SELECT to_jsonb(r)::text AS value FROM im.device_registration_rate_limits r WHERE user_id = \(bind: user)").first(decoding: StringValueRow.self)?.value == before)
                #expect(try await budget.retryAfter(sql, userID: user, now: now.addingTimeInterval(1)) == nil)
                try await budget.recordSuccess(sql, userID: user, now: now.addingTimeInterval(1))
                #expect(try await sql.raw("SELECT COUNT(*) AS value FROM im.device_registration_rate_limits WHERE user_id = \(bind: user) AND successful_registrations = 2 AND window_started_at = \(bind: now)").first(decoding: CountRow.self)?.value == 1)
            }
        }
    }

    @Test("Budget retry seconds match native window cutoffs without timestamp round trips",
          arguments: 0..<5, [-1, 0, 1])
    func budgetRetryTimestampPrecision(clock: Int, microseconds: Int64) async throws {
        try await withSeededRoom { database, sql in
            let instants: [Double] = [1_750_000_000, 1_750_000_000.1234567,
                946_684_800.1234567, 9_224_318_016_000 - 1000, -210_866_803_200 + 1000]
            let now = Date(timeIntervalSince1970: instants[clock])
            let window: Double = 5.25
            let cutoff = try #require(postgresPastTimestamp(now: now, interval: window))
            let key = try AccountEdgeClientRateLimitKey(base64Encoded: Data(repeating: 9, count: 32).base64EncodedString())
            let address = try AccountEdgeClientAddress("192.0.2.46")
            let missingHandle = try PublicHandle("retry_clock_missing")
            func edge(at date: Date) throws -> PostgresAccountEdgeClientRateLimiter {
                .init(database: database, policy: try .init(maximumRequests: 1, window: window), key: key, now: { date })
            }
            func directory(at date: Date) throws -> PostgresPublicIdentityDirectory {
                .init(database: database, policy: try .init(maximumQueries: 1, window: window), now: { date })
            }
            let initialEdge = try edge(at: now), initialDirectory = try directory(at: now)
            #expect(try await initialEdge.consume(address: address) == .allowed)
            #expect(try await initialDirectory.resolve(handle: missingHandle, actorUserID: senderID) == nil)
            for table in ["account_edge_client_rate_limits", "public_identity_lookup_rate_limits"] {
                try await sql.raw("UPDATE im.\(unsafeRaw: table) SET window_started_at = \(bind: cutoff)::timestamptz + INTERVAL '1 second' + \(bind: microseconds) * INTERVAL '1 microsecond'").run()
            }
            var expectedRetry: Int?
            for seconds in 1...6 {
                let later = now.addingTimeInterval(Double(seconds))
                let candidateCutoff = try #require(postgresPastTimestamp(now: later, interval: window))
                let expired = try await sql.raw("SELECT COUNT(*) AS value FROM im.account_edge_client_rate_limits WHERE window_started_at <= \(bind: candidateCutoff)").first(decoding: CountRow.self)?.value == 1
                if expired { expectedRetry = seconds; break }
            }
            let expected = try #require(expectedRetry)
            #expect(try await initialEdge.consume(address: address) == .rateLimited(retryAfterSeconds: expected))
            await #expect(throws: PublicIdentityDirectoryError.rateLimited(retryAfterSeconds: expected)) {
                try await initialDirectory.resolve(handle: missingHandle, actorUserID: senderID)
            }
            for table in ["account_edge_client_rate_limits", "public_identity_lookup_rate_limits"] {
                #expect(try await sql.raw("SELECT COUNT(*) AS value FROM im.\(unsafeRaw: table) WHERE window_started_at = \(bind: cutoff)::timestamptz + INTERVAL '1 second' + \(bind: microseconds) * INTERVAL '1 microsecond'").first(decoding: CountRow.self)?.value == 1)
            }
            // Waiting the reported whole seconds reaches the same SQL reset
            // boundary; the existing window is never moved by a denial.
            let resumed = now.addingTimeInterval(Double(expected))
            #expect(try await edge(at: resumed).consume(address: address) == .allowed)
            #expect(try await directory(at: resumed).resolve(handle: missingHandle, actorUserID: senderID) == nil)
            // Preserve the established bounded retry hint on clock rollback,
            // including a difference wider than a signed microsecond interval.
            let future = clock == 4 ? Date(timeIntervalSince1970: 9_224_318_016_000 - 1000) : now.addingTimeInterval(60)
            try await sql.raw("UPDATE im.account_edge_client_rate_limits SET window_started_at = \(bind: future), request_count = 2").run()
            try await sql.raw("UPDATE im.public_identity_lookup_rate_limits SET window_started_at = \(bind: future), query_count = 2").run()
            #expect(try await initialEdge.consume(address: address) == .rateLimited(retryAfterSeconds: 6))
            await #expect(throws: PublicIdentityDirectoryError.rateLimited(retryAfterSeconds: 6)) {
                try await initialDirectory.resolve(handle: missingHandle, actorUserID: senderID)
            }
        }
    }

    @Test("An expired device reset recovers while a shared snapshot remains valid for another device",
          arguments: [false, true])
    func sharedSnapshotAssignmentExpiry(published: Bool) async throws {
        try await withSeededRoom { database, sql in
            let base = Date(timeIntervalSince1970: 1_750_000_000)
            let userUUID = UUID(), firstUUID = UUID(), secondUUID = UUID()
            let user = UserID(uuid: userUUID), first = DeviceID(uuid: firstUUID), second = DeviceID(uuid: secondUUID)
            for device in [firstUUID, secondUUID] {
                try await sql.raw("INSERT INTO im.auth_devices(user_id, device_id, created_at, last_active_at) VALUES (\(bind: userUUID), \(bind: device), \(bind: base), \(bind: base))").run()
                try await sql.raw("INSERT INTO im.device_sync_cursors(user_id, device_id, state, reset_generation, acknowledged_sequence) VALUES (\(bind: userUUID), \(bind: device), 'ready', 1, 5)").run()
            }
            // A compacted history has projected through 9, but each device has
            // only acknowledged 5. Recovery must keep 5 until a new snapshot ACK.
            try await sql.raw("INSERT INTO im.user_sync_sequences(user_id, next_sequence) VALUES (\(bind: userUUID), 10)").run()
            try await sql.raw("INSERT INTO im.user_projection_checkpoints(user_id, projected_sequence, updated_at) VALUES (\(bind: userUUID), 9, \(bind: base))").run()
            try await sql.raw("INSERT INTO im.user_sync_retention(user_id, compacted_through_sequence, updated_at) VALUES (\(bind: userUUID), 9, \(bind: base))").run()
            let sync = PostgresSyncStore(database: database, capabilityLifetime: 60)
            let builder = PostgresSnapshotArtifactBuilder(database: database)
            let housekeeping = PostgresSyncHousekeepingStore(database: database)
            guard case .resetPreparing(let snapshotID, let generation, _) = try await sync.pull(userID: user, deviceID: first, syncToken: nil, maxRecords: 20, requireSnapshot: true, now: base) else { throw CancellationError() }
            let oldReceipt = try SyncReceipt(try #require(try await sql.raw("SELECT snapshot_receipt AS value FROM im.device_snapshot_resets WHERE device_id = \(bind: firstUUID)").first(decoding: StringValueRow.self)).value)
            let oldToken = try SyncToken(try #require(try await sql.raw("SELECT next_sync_token AS value FROM im.device_snapshot_resets WHERE device_id = \(bind: firstUUID)").first(decoding: StringValueRow.self)).value)
            if published { while try await builder.runOnce(now: base).claimed { try Task.checkCancellation() } }
            guard case .resetPreparing(let shared, let secondGeneration, _) = try await sync.pull(userID: user, deviceID: second, syncToken: nil, maxRecords: 20, requireSnapshot: true, now: base.addingTimeInterval(30)) else { throw CancellationError() }
            #expect(shared == snapshotID && secondGeneration == generation)
            func snapshot(_ table: String, key: String, id: UUID) async throws -> String {
                try #require(try await sql.raw("SELECT to_jsonb(r)::text AS value FROM im.\(unsafeRaw: table) r WHERE \(unsafeRaw: key) = \(bind: id)").first(decoding: StringValueRow.self)).value
            }
            let artifactBefore = try await snapshot("sync_snapshot_artifacts", key: "snapshot_id", id: snapshotID.uuidValue!)
            let secondBefore = try await snapshot("device_snapshot_resets", key: "device_id", id: secondUUID)
            let firstBefore = try await snapshot("device_snapshot_resets", key: "device_id", id: firstUUID)
            let firstCursorBefore = try await snapshot("device_sync_cursors", key: "device_id", id: firstUUID)
            let expiry = base.addingTimeInterval(60)
            #expect(try await housekeeping.purgeExpired(now: expiry.addingTimeInterval(-0.000001), projectionEffectRetention: IdempotencyPolicy.minimumServerRetention, limit: 1).recoveredResetCount == 0)
            let recovered = try await housekeeping.purgeExpired(now: expiry, projectionEffectRetention: IdempotencyPolicy.minimumServerRetention, limit: 1)
            #expect(recovered.recoveredResetCount == 1 && recovered.purgedSnapshotCount == 0)
            #expect(try await sql.raw("SELECT COUNT(*) AS value FROM im.device_sync_cursors WHERE device_id = \(bind: firstUUID) AND state = 'ready' AND reset_generation = 1 AND acknowledged_sequence = 5 AND pending_snapshot_id IS NULL").first(decoding: CountRow.self)?.value == 1)
            #expect(try await sql.raw("SELECT COUNT(*) AS value FROM im.device_snapshot_resets WHERE device_id = \(bind: firstUUID)").first(decoding: CountRow.self)?.value == 0)
            #expect(try await snapshot("device_snapshot_resets", key: "device_id", id: secondUUID) == secondBefore)
            #expect(try await snapshot("sync_snapshot_artifacts", key: "snapshot_id", id: snapshotID.uuidValue!) == artifactBefore)
            #expect(try await !housekeeping.purgeExpired(now: expiry, projectionEffectRetention: IdempotencyPolicy.minimumServerRetention, limit: 1).didWork)
            // The recovered device can reuse the live payload with a new receipt.
            guard case .resetPreparing(let reused, let newGeneration, _) = try await sync.pull(userID: user, deviceID: first, syncToken: nil, maxRecords: 20, requireSnapshot: true, now: expiry) else { throw CancellationError() }
            #expect(reused == snapshotID && newGeneration == generation)
            if !published { while try await builder.runOnce(now: expiry).claimed { try Task.checkCancellation() } }
            let resumedAt = expiry.addingTimeInterval(1)
            let firstManifest = try await sync.fetchSnapshotManifest(userID: user, deviceID: first, snapshotID: snapshotID, generation: generation, now: resumedAt)
            let secondManifest = try await sync.fetchSnapshotManifest(userID: user, deviceID: second, snapshotID: snapshotID, generation: generation, now: resumedAt)
            #expect(firstManifest.baseSequence == 9 && firstManifest.receipt != oldReceipt)
            #expect(firstManifest.expiresAt == expiry.addingTimeInterval(60) && secondManifest.expiresAt == base.addingTimeInterval(90))
            await #expect(throws: SyncStoreError.snapshotExpiredOrInvalid) {
                try await sync.acknowledgeSnapshot(userID: user, deviceID: first, snapshotID: snapshotID, generation: generation, baseSequence: 9, receipt: oldReceipt, now: resumedAt)
            }
            for (device, manifest) in [(first, firstManifest), (second, secondManifest)] {
                try await sync.acknowledgeSnapshot(userID: user, deviceID: device, snapshotID: snapshotID, generation: generation, baseSequence: 9, receipt: manifest.receipt, now: resumedAt)
                guard case .ready(let current, let records, _, _, _) = try await sync.pull(userID: user, deviceID: device, syncToken: manifest.nextSyncToken, maxRecords: 20, position: .init(generation: manifest.generation, appliedSequence: manifest.baseSequence), now: resumedAt) else { throw CancellationError() }
                #expect(current == generation && records.isEmpty)
            }
            await #expect(throws: SyncStoreError.invalidOrExpiredSyncToken) {
                try await sync.pull(userID: user, deviceID: first, syncToken: oldToken, maxRecords: 20, position: .init(generation: generation, appliedSequence: 9), now: resumedAt)
            }
            #expect(try await count("im.device_sync_cursors WHERE state = 'ready' AND reset_generation = 2 AND acknowledged_sequence = 9", on: sql) == 2)
        }
    }

    @Test("Creation coordination rejects native timestamp mismatches without publishing or completing recovery",
          arguments: 0..<6, ["created_before", "created_after", "expires_before", "expires_after", "matching"])
    func inviteCoordinatorTimestampPrecision(clock: Int, difference: String) async throws {
        try await withForwardOwnerDatabases(mode: .standard) { control, owner, sql, ownerSQL, room in
            let instants: [Double] = [1_750_000_000, 946_684_800 + 0.00000125,
                946_684_800 - 0.00000125, 1_750_000_000.1234567,
                -210_866_803_200 + 10.223, 9_224_318_016_000 - 1000.223]
            let base = Date(timeIntervalSince1970: instants[clock])
            let matches = difference == "matching"
            try await ownerSQL.raw("UPDATE im.room_memberships SET role = 'owner' WHERE user_id = \(bind: senderUUID)").run()
            // Production path: coordinator plus a room turn on the owner. Each
            // request carries the digest the issuer derives for its operation.
            let issuer = try GroupInviteSecretIssuer(rawKey: Data(repeating: 0x12, count: 32))
            let sequence = TestSequenceClock([base])
            let profile = try CapacityProfile(id: "standard", limits: .init(maxEligibleMembers: 100, maxCommandsPerWindow: 10, retryAfterSeconds: 1))
            let coordinator = ActorInvitationCoordinator(controlDatabase: control,
                room: invitationRoomPort(control: control, owner: owner, shardID: "room-b", capacityProfile: profile, now: { sequence.now() }),
                operations: invitationOperationPort(control: control, owner: owner, shardID: "room-b", issuer: issuer, capacityProfile: profile, now: { sequence.now() }),
                secretIssuer: issuer, now: { sequence.now() })
            if base.timeIntervalSince1970 <= 0 {
                let invalidClockIntent = try GroupInvitationOperationIntent(identity: .init(accountID: senderID, scope: .room(room), operation: .groupInvite(.init(uuid: UUID()))),
                    action: .create(lifetimeSeconds: 300, maximumApprovedUses: 5, expectedMembershipRevision: 0), confirmedUntilMilliseconds: 1_750_000_120_000)
                await #expect(throws: (any Error).self) {
                    _ = try await coordinator.admitOperation(.init(intent: invalidClockIntent), deadline: invitationTestDeadline())
                }
                #expect(try await count("im.room_operation_admissions WHERE domain = 'groupInvitation'", on: ownerSQL) == 0)
                #expect(try await count("im.group_invite_links", on: ownerSQL) == 0)
                return
            }
            func freeze() async throws -> (GroupInvitationOperationCommand, GroupInviteCreatePersistenceRequest) {
                let baseline = try await coordinator.operationBaseline(roomID: room, actorUserID: senderID, deadline: invitationTestDeadline())
                let intent = try GroupInvitationOperationIntent(identity: .init(accountID: senderID, scope: .room(room), operation: .groupInvite(.init(uuid: UUID()))),
                    action: .create(lifetimeSeconds: 300, maximumApprovedUses: 5, expectedMembershipRevision: baseline.membershipRevision),
                    confirmedUntilMilliseconds: UInt64(base.timeIntervalSince1970 * 1000) + 120_000)
                guard case .admitted(let admission) = try await coordinator.admitOperation(.init(intent: intent), deadline: invitationTestDeadline()) else { throw GroupInvitationServiceError.corruptPersistenceState }
                let command = try GroupInvitationOperationCommand(intent: intent, admission: admission)
                try await PostgresGroupInvitationControlCommandStore(database: control).save(command)
                return (command, try groupInvitationCreationRequest(command, issuer: issuer, policy: .standard, now: base))
            }
            let (firstCommand, first) = try await freeze(), (healthyCommand, healthy) = try await freeze()
            let ownerOperations = invitationOperationPort(control: control, owner: owner, shardID: "room-b", issuer: issuer, capacityProfile: profile, now: { sequence.now() })
            _ = try await ownerOperations.submit(.init(command: firstCommand), invitationTestDeadline())
            _ = try await ownerOperations.submit(.init(command: healthyCommand), invitationTestDeadline())
            func create(_ request: GroupInviteCreatePersistenceRequest, at time: Date) async throws -> GroupInviteID {
                sequence.set([time])
                let command = request.operationID == first.operationID ? firstCommand : healthyCommand
                guard case .receipt(let proof) = try await coordinator.recoverOperation(.init(intent: command.intent, action: .query), deadline: invitationTestDeadline()),
                    case .applied(.inviteCreated(let id, _, _, _)) = proof.outcome else { throw GroupInvitationServiceError.corruptPersistenceState }
                #expect(proof.validates(intent: command.intent))
                return id
            }
            if !matches {
                let column = difference.hasPrefix("created") ? "created_at" : "expires_at"
                let delta: Int64 = difference.hasSuffix("before") ? -1 : 1
                // Model a disagreement between independently persisted
                // bindings; both timestamps remain valid and encodable.
                try await ownerSQL.raw("UPDATE im.group_invite_links SET \(unsafeRaw: column) = \(unsafeRaw: column) + \(bind: delta) * INTERVAL '1 microsecond' WHERE invite_id = \(bind: first.inviteID.uuidValue!)").run()
            }
            let directory = PostgresGroupInviteDirectory(database: control)
            _ = try await directory.prepare(first)
            _ = try await directory.prepare(healthy)
            func snapshot(_ database: any SQLDatabase, table: String, key: String, id: UUID) async throws -> String {
                try #require(try await database.raw("SELECT to_jsonb(r)::text AS value FROM im.\(unsafeRaw: table) r WHERE \(unsafeRaw: key) = \(bind: id)").first(decoding: StringValueRow.self)).value
            }
            let ownerBefore = try await snapshot(ownerSQL, table: "group_invite_links", key: "invite_id", id: first.inviteID.uuidValue!)
            let directoryBefore = try await snapshot(sql, table: "group_invite_directory", key: "invite_id", id: first.inviteID.uuidValue!)
            let jobBefore = try await snapshot(sql, table: "group_invite_creation_recovery", key: "operation_id", id: first.operationID.uuidValue!)
            for _ in 0..<2 {
                if matches {
                    #expect(try await create(first, at: base.addingTimeInterval(1)) == first.inviteID)
                } else {
                    await #expect(throws: GroupInviteDirectoryError.ownerResultMismatch) {
                        _ = try await create(first, at: base.addingTimeInterval(1))
                    }
                    #expect(try await snapshot(sql, table: "group_invite_directory", key: "invite_id", id: first.inviteID.uuidValue!) == directoryBefore)
                    #expect(try await snapshot(sql, table: "group_invite_creation_recovery", key: "operation_id", id: first.operationID.uuidValue!) == jobBefore)
                }
            }
            let recoveredAt = base.addingTimeInterval(31)
            sequence.set([recoveredAt])
            let worker = GroupInviteCreationRecoveryWorker(jobs: directory, coordinator: coordinator, deadline: invitationTestDeadline, now: { recoveredAt })
            let report = try await worker.runOnce(limit: 2)
            #expect(report.attempted == (matches ? 1 : 2) && report.completed == 1 && report.paused == (matches ? 0 : 1))
            #expect(report.deferred == 0 && report.lostClaim == 0)
            #expect(try await worker.runOnce(limit: 2).attempted == 0)
            #expect(try await directory.resolve(tokenDigest: healthy.tokenDigest)?.inviteID == healthy.inviteID)
            #expect((try await directory.resolve(tokenDigest: first.tokenDigest) != nil) == matches)
            if !matches {
                #expect(try await snapshot(sql, table: "group_invite_directory", key: "invite_id", id: first.inviteID.uuidValue!) == directoryBefore)
                #expect(try await sql.raw("SELECT COUNT(*) AS value FROM im.group_invite_creation_recovery WHERE operation_id = \(bind: first.operationID.uuidValue!) AND state = 'paused' AND last_error_code = 'conflicting_evidence' AND attempt_count = 1 AND claim_token IS NULL AND lease_expires_at IS NULL").first(decoding: CountRow.self)?.value == 1)
                await #expect(throws: GroupInviteDirectoryError.ownerResultMismatch) {
                    _ = try await create(first, at: recoveredAt)
                }
            }
            #expect(try await snapshot(ownerSQL, table: "group_invite_links", key: "invite_id", id: first.inviteID.uuidValue!) == ownerBefore)
            #expect(try await count("im.group_invite_links", on: ownerSQL) == 2)
            #expect(try await count("im.group_invite_directory WHERE state = 'ready'", on: sql) == (matches ? 2 : 1))
        }
    }


    @Test("Invite creation preserves exact control and owner timestamps across foreground, recovery and owner-first recovery",
          arguments: 0..<6, ["foreground", "recovery", "owner_first"])
    func inviteCreationBindingPrecision(clock: Int, path: String) async throws {
        try await withForwardOwnerDatabases(mode: .standard) { control, owner, sql, ownerSQL, room in
            let instants: [Double] = [1_750_000_000, 946_684_800 + 0.00000125,
                946_684_800 - 0.00000125, 1_750_000_000.1234567,
                -210_866_803_200 + 10.223, 9_224_318_016_000 - 1000.223]
            let base = Date(timeIntervalSince1970: instants[clock])
            try await ownerSQL.raw("UPDATE im.room_memberships SET role = 'owner' WHERE user_id = \(bind: senderUUID)").run()
            let directory = PostgresGroupInviteDirectory(database: control)
            // Production path: coordinator plus a room turn on the owner. The
            // request carries the issued digest, and foreground creation mints
            // its preset invite ID at `base`, so every path binds identically.
            let issuer = try GroupInviteSecretIssuer(rawKey: Data(repeating: 0x62, count: 32))
            let operation = GroupInviteOperationID(uuid: UUID())
            let sequence = TestSequenceClock([base])
            let profile = try CapacityProfile(id: "standard", limits: .init(maxEligibleMembers: 100, maxCommandsPerWindow: 10, retryAfterSeconds: 1))
            let coordinator = ActorInvitationCoordinator(controlDatabase: control,
                room: invitationRoomPort(control: control, owner: owner, shardID: "room-b", capacityProfile: profile, now: { sequence.now() }),
                operations: invitationOperationPort(control: control, owner: owner, shardID: "room-b", issuer: issuer, capacityProfile: profile, now: { sequence.now() }),
                secretIssuer: issuer, now: { sequence.now() })
            if base.timeIntervalSince1970 <= 0 {
                let invalidClockIntent = try GroupInvitationOperationIntent(identity: .init(accountID: senderID, scope: .room(room), operation: .groupInvite(.init(uuid: UUID()))),
                    action: .create(lifetimeSeconds: 300, maximumApprovedUses: 5, expectedMembershipRevision: 0), confirmedUntilMilliseconds: 1_750_000_120_000)
                await #expect(throws: (any Error).self) {
                    _ = try await coordinator.admitOperation(.init(intent: invalidClockIntent), deadline: invitationTestDeadline())
                }
                #expect(try await count("im.room_operation_admissions WHERE domain = 'groupInvitation'", on: ownerSQL) == 0)
                #expect(try await count("im.group_invite_links", on: ownerSQL) == 0)
                return
            }
            let baseline = try await coordinator.operationBaseline(roomID: room, actorUserID: senderID, deadline: invitationTestDeadline())
            let frozenIntent = try GroupInvitationOperationIntent(identity: .init(accountID: senderID, scope: .room(room), operation: .groupInvite(operation)),
                action: .create(lifetimeSeconds: 300, maximumApprovedUses: 5, expectedMembershipRevision: baseline.membershipRevision),
                confirmedUntilMilliseconds: UInt64(base.timeIntervalSince1970 * 1000) + 120_000)
            guard case .admitted(let admission) = try await coordinator.admitOperation(.init(intent: frozenIntent), deadline: invitationTestDeadline()) else { throw GroupInvitationServiceError.corruptPersistenceState }
            let command = try GroupInvitationOperationCommand(intent: frozenIntent, admission: admission)
            let request = try groupInvitationCreationRequest(command, issuer: issuer, policy: .standard, now: base)
            let deadline = request.expiresAt
            func create(at time: Date) async throws -> GroupInvitationOperationReceipt {
                sequence.set([time])
                guard case .receipt(let proof) = try await coordinator.submitOperation(.init(command: command), deadline: invitationTestDeadline()) else { throw GroupInvitationServiceError.corruptPersistenceState }
                #expect(proof.validates(intent: frozenIntent))
                return proof
            }
            func active(at time: Date) async throws -> [ActorGroupInviteLinkWire] {
                sequence.set([time])
                guard case .active(let links) = try await coordinator.active(.init(roomID: room, actorUserID: senderID),
                    deadline: invitationTestDeadline()) else { throw GroupInvitationServiceError.corruptPersistenceState }
                return links
            }
            if path != "foreground" {
                try await PostgresGroupInvitationControlCommandStore(database: control).save(command)
                _ = try await directory.prepare(request)
                if path == "owner_first" {
                    let operations = invitationOperationPort(control: control, owner: owner, shardID: "room-b", issuer: issuer, capacityProfile: profile, now: { sequence.now() })
                    _ = try await operations.submit(.init(command: command), invitationTestDeadline())
                }
                let recoveredAt = base.addingTimeInterval(31)
                sequence.set([recoveredAt])
                let result = try await GroupInviteCreationRecoveryWorker(jobs: directory, coordinator: coordinator,
                    deadline: invitationTestDeadline, now: { recoveredAt }).runOnce(limit: 1)
                #expect(result.attempted == 1 && result.completed == 1 && result.deferred == 0 && result.paused == 0)
            }
            let first = try await create(at: path == "foreground" ? base : base.addingTimeInterval(32))
            #expect(first.validates(intent: frozenIntent))
            let exactTimestamps = try #require(request.persistedTimestamps)
            for (database, table) in [(sql, "group_invite_directory"), (ownerSQL, "group_invite_links")] {
                #expect(try await database.raw("SELECT COUNT(*) AS value FROM im.\(unsafeRaw: table) WHERE created_at = \(bind: exactTimestamps.createdAt) AND expires_at = \(bind: exactTimestamps.expiresAt)").first(decoding: CountRow.self)?.value == 1)
            }
            func binding(_ database: any SQLDatabase, table: String) async throws -> String {
                try #require(try await database.raw("SELECT jsonb_build_object('created', created_at, 'expires', expires_at)::text AS value FROM im.\(unsafeRaw: table)").first(decoding: StringValueRow.self)).value
            }
            let controlBinding = try await binding(sql, table: "group_invite_directory")
            let ownerBinding = try await binding(ownerSQL, table: "group_invite_links")
            #expect(controlBinding == ownerBinding)
            #expect(try await count("im.group_invite_directory WHERE state = 'ready'", on: sql) == 1)
            #expect(try await count("im.group_invite_creation_recovery WHERE state = 'completed'", on: sql) == 1)
            let later = base.addingTimeInterval(40)
            let replay = try await create(at: later)
            #expect(replay == first)
            #expect(try await active(at: later).first?.inviteID == request.inviteID)
            #expect(try await GroupInviteCreationRecoveryWorker(jobs: directory, coordinator: coordinator,
                deadline: invitationTestDeadline, now: { later }).runOnce().attempted == 0)
            let edge = deadline.addingTimeInterval(-0.00000025)
            let stillLive = try await sql.raw("SELECT COUNT(*) AS value FROM im.group_invite_directory WHERE expires_at > \(bind: edge)").first(decoding: CountRow.self)?.value == 1
            let atEdge = try await create(at: edge)
            #expect(atEdge == first)
            #expect(try await active(at: edge).count == (stillLive ? 1 : 0))
            #expect(try await binding(sql, table: "group_invite_directory") == controlBinding)
            #expect(try await binding(ownerSQL, table: "group_invite_links") == ownerBinding)
            #expect(try await count("im.group_invite_links", on: ownerSQL) == 1)
        }
    }

    @Test("Terminal housekeeping preserves fresh rows when retention disappears in timestamp encoding",
          arguments: [false, true], [0, 1, 2])
    func housekeepingRetentionPrecision(worker: Bool, clock: Int) async throws {
        try await withSeededRoom { database, sql in
            let instants: [Double] = [1_750_000_000, 946_684_800 + 0.00000075, 9_224_318_016_000 - 10]
            let intervals: [Double] = [0.000000001, 0.00000025, 0.0001]
            let now = Date(timeIntervalSince1970: instants[clock])
            let old = now.addingTimeInterval(-1)
            let retention = intervals[clock]
            let replayRetention = IdempotencyPolicy.minimumServerRetention
            let oldID = UUID(), freshID = UUID(), pendingID = UUID()
            for (id, time, state) in [(oldID, old, "completed"), (freshID, now, "completed"), (pendingID, old, "pending")] {
                let completedAt: Date? = state == "completed" ? time : nil
                try await sql.raw("""
                    INSERT INTO im.profile_security_invalidation_outbox
                        (source_event_id, source_user_id, profile_state, revision,
                         profile_updated_at, state, created_at, completed_at)
                    VALUES (\(bind: id), \(bind: senderUUID), 'hidden', 1,
                            \(bind: time), \(bind: state), \(bind: time), \(bind: completedAt))
                    """).run()
            }
            func snapshot() async throws -> String {
                guard let row = try await sql.raw("""
                    SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY source_event_id), '[]'::jsonb)::text AS value
                    FROM im.profile_security_invalidation_outbox r
                    """).first(decoding: StringValueRow.self) else { throw CancellationError() }
                return row.value
            }
            let store = PostgresControlPlaneHousekeepingStore(database: database)
            let before = try await snapshot()
            for _ in 0..<2 {
                await #expect(throws: ControlPlaneHousekeepingError.corruptPersistenceState) {
                    if worker {
                        return try await ControlPlaneHousekeepingWorker(store: store, retention: retention, now: { now }).runOnce(limit: 1_024)
                    }
                    return try await store.purgeTerminal(now: now, retention: retention,
                        idempotencyRetention: replayRetention, limit: 1_024)
                }
                #expect(try await snapshot() == before)
            }
            let first = try await ControlPlaneHousekeepingWorker(store: store, retention: 0.5, now: { now }).runOnce(limit: 1_024)
            #expect(first == .init(deletedRows: 1))
            let remaining = try await snapshot()
            #expect(remaining.contains(freshID.uuidString.lowercased()))
            #expect(remaining.contains(pendingID.uuidString.lowercased()))
            #expect(!remaining.contains(oldID.uuidString.lowercased()))
            let repeated = try await store.purgeTerminal(now: now, retention: 0.5,
                idempotencyRetention: replayRetention, limit: 1_024)
            #expect(!repeated.didWork)
            #expect(try await snapshot() == remaining)
            let later = now.addingTimeInterval(1)
            let second = try await ControlPlaneHousekeepingWorker(store: store, retention: 0.5, now: { later }).runOnce(limit: 1_024)
            #expect(second == .init(deletedRows: 1))
            #expect(try await count("im.profile_security_invalidation_outbox WHERE state = 'pending'", on: sql) == 1)
            #expect(try await count("im.profile_security_invalidation_outbox", on: sql) == 1)
        }
    }

    @Test("Budget windows must remain strictly positive after PostgreSQL encoding and recover without changing prior rows",
          arguments: [0, 1, 2])
    func budgetCutoffPrecision(clock: Int) async throws {
        try await withSeededRoom { database, sql in
            let instants: [Double] = [1_750_000_000, 946_684_800 + 0.00000075, 9_224_318_016_000 - 10]
            let windows: [Double] = [0.000000001, 0.00000025, 0.0001]
            let invalidNow = Date(timeIntervalSince1970: instants[clock])
            let invalidWindow = windows[clock]
            let initialNow = invalidNow.addingTimeInterval(-1)
            let key = try AccountEdgeClientRateLimitKey(base64Encoded: Data(repeating: 8, count: 32).base64EncodedString())
            let address = try AccountEdgeClientAddress("192.0.2.44")
            let newAddress = try AccountEdgeClientAddress("192.0.2.45")
            let missingHandle = try PublicHandle("clock_missing")
            func edge(at date: Date, window: Double) throws -> PostgresAccountEdgeClientRateLimiter {
                .init(database: database, policy: try .init(maximumRequests: 1, window: window), key: key, now: { date })
            }
            func directory(at date: Date, window: Double) throws -> PostgresPublicIdentityDirectory {
                .init(database: database, policy: try .init(maximumQueries: 1, window: window), now: { date })
            }
            func snapshot() async throws -> String {
                let row = try await sql.raw("""
                    SELECT jsonb_build_object(
                        'edge', (SELECT jsonb_agg(to_jsonb(r) ORDER BY client_key) FROM im.account_edge_client_rate_limits r),
                        'lookup', (SELECT jsonb_agg(to_jsonb(r) ORDER BY actor_user_id) FROM im.public_identity_lookup_rate_limits r)
                    )::text AS value
                    """).first(decoding: StringValueRow.self)
                guard let decoded = row else { throw CancellationError() }
                return decoded.value
            }
            let initialEdge = try edge(at: initialNow, window: 0.5)
            let initialDirectory = try directory(at: initialNow, window: 0.5)
            #expect(try await initialEdge.consume(address: address) == .allowed)
            #expect(try await initialDirectory.resolve(handle: missingHandle, actorUserID: senderID) == nil)
            let before = try await snapshot()
            let invalidEdge = try edge(at: invalidNow, window: invalidWindow)
            let invalidDirectory = try directory(at: invalidNow, window: invalidWindow)
            for candidate in [address, newAddress] {
                await #expect(throws: AccountEdgeClientRateLimitError.unavailable) {
                    try await invalidEdge.consume(address: candidate)
                }
                #expect(try await snapshot() == before)
            }
            for actor in [senderID, UserID(uuid: memberTwoUUID)] {
                await #expect(throws: PublicIdentityDirectoryError.unavailable) {
                    try await invalidDirectory.resolve(handle: missingHandle, actorUserID: actor)
                }
                #expect(try await snapshot() == before)
            }
            await #expect(throws: AccountEdgeClientRateLimitError.unavailable) {
                try await invalidEdge.purgeExpired(limit: 10)
            }
            #expect(try await snapshot() == before)
            // Even a cutoff that fits cannot make an out-of-range current clock valid.
            let outside = try edge(at: Date(timeIntervalSince1970: 9_224_318_016_000), window: 60)
            await #expect(throws: AccountEdgeClientRateLimitError.unavailable) {
                try await outside.purgeExpired(limit: 10)
            }
            #expect(try await snapshot() == before)
            #expect(try await initialEdge.consume(address: address) == .rateLimited(retryAfterSeconds: 1))
            await #expect(throws: PublicIdentityDirectoryError.rateLimited(retryAfterSeconds: 1)) {
                try await initialDirectory.resolve(handle: missingHandle, actorUserID: senderID)
            }
            let recoveredEdge = try edge(at: invalidNow, window: 0.5)
            let recoveredDirectory = try directory(at: invalidNow, window: 0.5)
            #expect(try await recoveredEdge.consume(address: address) == .allowed)
            #expect(try await recoveredDirectory.resolve(handle: missingHandle, actorUserID: senderID) == nil)
            #expect(try await recoveredEdge.consume(address: address) == .rateLimited(retryAfterSeconds: 1))
            await #expect(throws: PublicIdentityDirectoryError.rateLimited(retryAfterSeconds: 1)) {
                try await recoveredDirectory.resolve(handle: missingHandle, actorUserID: senderID)
            }
            #expect(try await recoveredEdge.purgeExpired(limit: 10) == 0)
            let later = try edge(at: invalidNow.addingTimeInterval(1), window: 0.5)
            #expect(try await later.purgeExpired(limit: 10) == 1)
        }
    }

    @Test("Shared snapshot expiry never precedes a device assignment or shrinks during reuse",
          arguments: 0..<6, [false, true])
    func snapshotExtensionTimestampPrecision(index: Int, published: Bool) async throws {
        try await withSeededRoom { database, sql in
            let clocks: [Double] = [1_750_000_000, -210_866_803_200 + 10, 9_224_318_016_000 - 10,
                -210_866_803_200 + 10, 9_224_318_016_000 - 10, 1_750_000_000]
            let lifetimes: [Double] = [1, 1, 1, 0.223, 1, 1]
            let deltas: [Int64] = [-1, -1, -1, 1, 1, 0]
            let now = Date(timeIntervalSince1970: clocks[index])
            let firstAt = now.addingTimeInterval(-1), deadline = now.addingTimeInterval(lifetimes[index])
            let delta = deltas[index]
            let userUUID = UUID(), firstUUID = UUID(), secondUUID = UUID()
            let user = UserID(uuid: userUUID), first = DeviceID(uuid: firstUUID), second = DeviceID(uuid: secondUUID)
            for device in [firstUUID, secondUUID] {
                try await sql.raw("INSERT INTO im.auth_devices (user_id, device_id, created_at, last_active_at) VALUES (\(bind: userUUID), \(bind: device), \(bind: firstAt), \(bind: firstAt))").run()
            }
            let store = PostgresSyncStore(database: database, capabilityLifetime: lifetimes[index])
            guard case .resetPreparing(let snapshotID, let generation, _) = try await store.pull(userID: user, deviceID: first,
                syncToken: nil, maxRecords: 20, requireSnapshot: true, now: firstAt) else { throw CancellationError() }
            let builder = PostgresSnapshotArtifactBuilder(database: database, leaseDuration: 1)
            var originalDigest: String?
            if published {
                while try await builder.runOnce(now: firstAt).claimed { try Task.checkCancellation() }
                originalDigest = try await store.fetchSnapshotManifest(userID: user, deviceID: first, snapshotID: snapshotID, generation: generation, now: firstAt).rootDigest
            }
            // Seed an exact retained artifact deadline. It remains later than
            // the earlier device's assignment; the new assignment must extend
            // it when needed and must never shorten it.
            try await sql.raw("UPDATE im.sync_snapshot_artifacts SET expires_at = \(bind: deadline)::timestamptz + \(bind: delta) * INTERVAL '1 microsecond'").run()
            #expect(try await count("im.sync_snapshot_artifacts a JOIN im.device_snapshot_resets r USING (snapshot_id) WHERE a.expires_at >= r.expires_at", on: sql) == 1)
            let firstAssignment = try #require(try await sql.raw("SELECT to_jsonb(r)::text AS value FROM im.device_snapshot_resets r WHERE device_id = \(bind: firstUUID)").first(decoding: StringValueRow.self)).value
            guard case .resetPreparing(let reused, let secondGeneration, _) = try await store.pull(userID: user, deviceID: second,
                syncToken: nil, maxRecords: 20, requireSnapshot: true, now: now) else { throw CancellationError() }
            #expect(reused == snapshotID && secondGeneration == generation)
            #expect(try await count("im.sync_snapshot_artifacts", on: sql) == 1)
            #expect(try await sql.raw("SELECT COUNT(*) AS value FROM im.sync_snapshot_artifacts WHERE expires_at = \(bind: deadline)::timestamptz + \(bind: max(delta, 0)) * INTERVAL '1 microsecond'").first(decoding: CountRow.self)?.value == 1)
            #expect(try await count("im.sync_snapshot_artifacts a JOIN im.device_snapshot_resets r USING (snapshot_id) WHERE a.expires_at >= r.expires_at", on: sql) == 2)
            #expect(try await sql.raw("SELECT COUNT(*) AS value FROM im.device_snapshot_resets WHERE device_id = \(bind: secondUUID) AND expires_at = \(bind: deadline)").first(decoding: CountRow.self)?.value == 1)
            #expect(try await sql.raw("SELECT to_jsonb(r)::text AS value FROM im.device_snapshot_resets r WHERE device_id = \(bind: firstUUID)").first(decoding: StringValueRow.self)?.value == firstAssignment)
            if !published {
                while try await builder.runOnce(now: now).claimed { try Task.checkCancellation() }
            }
            let manifest = try await store.fetchSnapshotManifest(userID: user, deviceID: second, snapshotID: snapshotID, generation: generation, now: now)
            if let originalDigest { #expect(manifest.rootDigest == originalDigest) }
            #expect(try await sql.raw("SELECT COUNT(*) AS value FROM im.sync_snapshot_artifacts WHERE state = 'published' AND expires_at = \(bind: deadline)::timestamptz + \(bind: max(delta, 0)) * INTERVAL '1 microsecond'").first(decoding: CountRow.self)?.value == 1)
            try await store.acknowledgeSnapshot(userID: user, deviceID: second, snapshotID: snapshotID, generation: generation, baseSequence: manifest.baseSequence, receipt: manifest.receipt, now: now)
            guard case .ready(let resumed, let records, _, _, _) = try await store.pull(userID: user, deviceID: second, syncToken: manifest.nextSyncToken, maxRecords: 20, position: .init(generation: manifest.generation, appliedSequence: manifest.baseSequence), now: now) else { throw CancellationError() }
            #expect(resumed == generation && records.isEmpty)
        }
    }



    @Test("Profile and receipt propagation recover at retry limits without duplicating recipient effects",
          arguments: ["profile", "receipt"], 0..<12)
    func propagationRetryCounterBoundary(path: String, index: Int) async throws {
        try await withForwardOwnerDatabases(mode: .standard) { database, userDatabase, sql, userSQL, _ in
            let base = Date(timeIntervalSince1970: 1_750_000_000.1234567)
            let now = base.addingTimeInterval(30)
            let counterIndex = index % 6, fails = index >= 6, expired = counterIndex >= 3
            let counters: [Int64] = [0, Int64.max - 1, Int64.max, 1, Int64.max - 1, Int64.max]
            let starting = counters[counterIndex]
            let profile = try forwardImportTestProfile()
            let primary = UUID(), healthy = UUID()
            var primaryRoom = UUID()
            for (offset, actor) in [senderUUID, memberThreeUUID].enumerated() {
                let time = base.addingTimeInterval(Double(offset))
                let direct = try DirectRoomOperationTestFixture(store: PostgresDirectMessagingStore(database: database, identityReader: PostgresDirectRoomIdentityReader(database: database), projectionDelivery: SuccessfulProjectionDelivery()), capacityProfile: profile, roomShardID: "room-a", now: { time })
                let room = try await direct.openedIdentity(actorUserID: .init(uuid: actor), operationID: .init(uuid: UUID()), targetUserID: .init(uuid: memberTwoUUID), firstSubmissionDeadlineMilliseconds: DirectRoomOperationTestFixture.deadline(time))
                if offset == 0 { primaryRoom = try #require(room.roomID.uuidValue) }
                let sender = try SendMessageService(store: PolicyAuthorizedTestWriteStore(database: database, controlDatabase: database,
                store: PostgresRoomWriteStore(database: database), shardID: "room-a", epoch: 0), capacityProfile: profile, limits: .init(maxUTF8Bytes: 64), now: { time })
                guard case .accepted = try await sender.send(.init(roomID: room.roomID, actorUserID: .init(uuid: actor), clientMessageID: .init(uuid: UUID()), text: "propagation retry")) else { throw CancellationError() }
                let operation = offset == 0 ? primary : healthy
                if path == "profile" {
                    let directory = PostgresPublicIdentityDirectory(database: database, policy: try .init(maximumQueries: 10, window: 60), makeUUID: { operation }, now: { time })
                    _ = try await directory.updateDisplayName(for: .init(uuid: actor), displayName: "Retry profile \(offset)")
                    try await seedProfileSecurityInvalidation(on: sql, event: operation, user: actor, now: time)
                } else {
                    let preferences = PostgresAccountPreferencePersistence(database: database,
                        projectionDelivery: SuccessfulProjectionDelivery())
                    guard case .receipt(let proof) = try await preferences.executePreferenceFixture(owner: .init(uuid: actor),
                        operation: .readReceiptPreference(.init(uuid: operation)),
                        value: .readReceipt(allowsDirectReadReceipts: false, allowsGroupReadReceipts: true), now: time),
                        case .applied = proof.outcome else { throw CancellationError() }
                }
            }
            if path == "receipt" {
                try await sql.raw("CREATE TABLE im.test_retry_receipt_failure(operation_id uuid PRIMARY KEY)").run()
                if fails {
                    try await sql.raw("INSERT INTO im.test_retry_receipt_failure VALUES (\(bind: primary))").run()
                }
                try await sql.raw("""
                    CREATE FUNCTION im.test_retry_receipt_finalize() RETURNS trigger LANGUAGE plpgsql AS $$
                    BEGIN
                        IF NEW.state = 'completed' AND EXISTS (
                            SELECT 1 FROM im.test_retry_receipt_failure f WHERE f.operation_id = NEW.operation_id
                        ) THEN
                            RAISE EXCEPTION 'injected receipt completion failure' USING ERRCODE = '08006';
                        END IF;
                        RETURN NEW;
                    END $$
                    """).run()
                try await sql.raw("CREATE TRIGGER test_retry_receipt_finalize BEFORE UPDATE ON im.read_receipt_preference_propagation_outbox FOR EACH ROW EXECUTE FUNCTION im.test_retry_receipt_finalize()").run()
            }
            let table = path == "profile" ? "profile_security_invalidation_outbox" : "read_receipt_preference_propagation_outbox"
            let key = path == "profile" ? "source_event_id" : "operation_id"
            try await sql.raw("UPDATE im.\(unsafeRaw: table) SET retry_count = CASE WHEN \(unsafeRaw: key) = \(bind: primary) THEN \(bind: starting) ELSE 0 END").run()
            if expired { try await sql.raw("UPDATE im.\(unsafeRaw: table) SET state = 'claimed', claim_token = \(bind: UUID()), lease_expires_at = \(bind: now)").run() }
            let event = path == "profile" ? primary : receiptTombstoneSourceEventID(operationID: primary, roomID: primaryRoom)
            actor Shadow: UserShardProjectionDelivering {
                let event: UUID
                var fails: Bool
                init(event: UUID, fails: Bool) { self.event = event; self.fails = fails }
                func deliverToCurrentShard(userID: UserID, sourceEventID: EventID, projectionKinds: Set<String>) async throws -> UInt64? {
                    fails && sourceEventID.uuidValue == event ? nil : 1
                }
                func recover() { fails = false }
            }
            let shadow = Shadow(event: event, fails: fails)
            let clock = TestSequenceClock([now])
            let profileWorker = ProfileSecurityInvalidationWorker(database: database, projectionDelivery: shadow, now: { clock.now() })
            let receiptWorker = ReadReceiptPreferencePropagationWorker(database: database, retryPolicy: .init(initialDelay: 2, maximumDelay: 2, maximumAttempts: 10, jitterFraction: 0), now: { clock.now() })
            // 瞬时失败不再因预算耗尽而暂停，因此失败路径只释放重试；
            // 下面的 replay 覆盖改为显式构造暂停行。
            let pauses = false
            if path == "profile" {
                if fails {
                    await #expect(throws: ProfileSecurityInvalidationError.missingControlProjection) { try await profileWorker.runOnce(limit: 2) }
                } else {
                    #expect(try await profileWorker.runOnce(limit: 2) == .init(claimedUpdateCount: 2, projectedRecipientCount: 2, completedUpdateCount: 2))
                }
            } else {
                #expect(try await receiptWorker.runOnce(limit: 2) == .init(claimedOperationCount: 2,
                    projectedRoomCount: 2, completedOperationCount: fails ? 1 : 2,
                    releasedOperationCount: fails && !pauses ? 1 : 0, pausedOperationCount: pauses ? 1 : 0))
                let expected = fails ? (starting == Int64.max ? Int64.max : starting + 1) : starting
                #expect(try await sql.raw("SELECT retry_count AS value FROM im.read_receipt_preference_propagation_outbox WHERE operation_id = \(bind: primary)").first(decoding: CountRow.self)?.value == expected)
            }
            func primaryEffects() async throws -> String {
                if path == "receipt" {
                    return try #require(try await sql.raw("SELECT jsonb_agg(to_jsonb(e) ORDER BY user_id, projection_kind)::text AS value FROM im.user_state_event_outbox e WHERE source_event_id = \(bind: event) AND projection_kind = 'direct_read_receipt'").first(decoding: StringValueRow.self)).value
                }
                let row = try await sql.raw("SELECT jsonb_agg(to_jsonb(e) ORDER BY user_id, projection_kind)::text AS value FROM im.user_projection_effects e WHERE source_event_id = \(bind: event) AND projection_kind IN ('direct_room_profile', 'profile_invalidation', 'direct_read_receipt')").first(decoding: StringValueRow.self)
                return try #require(row).value
            }
            let firstEffects = try await primaryEffects()
            let effectsTable = path == "receipt" ? "user_state_event_outbox" : "user_projection_effects"
            #expect(try await sql.raw("SELECT COUNT(*) AS value FROM im.\(unsafeRaw: effectsTable) WHERE source_event_id = \(bind: event) AND projection_kind IN ('direct_room_profile', 'profile_invalidation', 'direct_read_receipt')").first(decoding: CountRow.self)?.value == (path == "profile" ? 1 : 2))
            if path == "receipt" {
                #expect(try await count("im.user_sync_log WHERE projection_kind = 'direct_read_receipt'", on: sql) == 0)
                try await sql.raw("DELETE FROM im.test_retry_receipt_failure").run()
            }
            await shadow.recover()
            if fails {
                clock.set([now.addingTimeInterval(1)])
                if path == "profile" {
                    // The failed lease still owns the first update; the other
                    // update can finish before that lease becomes reclaimable.
                    #expect(try await profileWorker.runOnce(limit: 2) == .init(claimedUpdateCount: 1, projectedRecipientCount: 1, completedUpdateCount: 1))
                } else {
                    #expect(try await receiptWorker.runOnce(limit: 2).claimedOperationCount == 0)
                    if fails {
                        // 新契约下暂停只来自确定性失败；这里显式构造暂停行，
                        // 以便仍然覆盖 operator replay 的恢复路径。
                        try await sql.raw("""
                            UPDATE im.read_receipt_preference_propagation_outbox
                            SET state = 'paused', paused_at = \(bind: now), next_attempt_at = NULL,
                                claim_token = NULL, lease_expires_at = NULL
                            WHERE operation_id = \(bind: primary)
                            """).run()
                        let command = DurableWorkReplayCommand(operationID: UUID(), target: try .init(kind: .readReceiptPreferencePropagation, sourceEventID: .init(uuid: primary), targetUserID: senderID), reason: .dependencyRecovered)
                        let replay = try await PostgresDurableWorkReplayStore(database: database).replay(command, operatorPrincipal: "integration-test", now: now.addingTimeInterval(2))
                        #expect(replay.outcome == .requeued)
                    }
                }
                clock.set([now.addingTimeInterval(30)])
                if path == "profile" {
                    #expect(try await profileWorker.runOnce(limit: 2) == .init(claimedUpdateCount: 1, projectedRecipientCount: 1, completedUpdateCount: 1))
                } else {
                    #expect(try await receiptWorker.runOnce(limit: 2) == .init(claimedOperationCount: 1, projectedRoomCount: 1, completedOperationCount: 1))
                }
            }
            #expect(try await primaryEffects() == firstEffects)
            #expect(try await count("im.\(table) WHERE state = 'completed' AND claim_token IS NULL AND lease_expires_at IS NULL", on: sql) == 2)
            if path == "profile" {
                let increments: Int64 = (expired ? 1 : 0) + (fails ? 1 : 0)
                let expected = starting > Int64.max - increments ? Int64.max : starting + increments
                #expect(try await sql.raw("SELECT retry_count AS value FROM im.profile_security_invalidation_outbox WHERE source_event_id = \(bind: primary)").first(decoding: CountRow.self)?.value == expected)
                #expect(try await profileWorker.runOnce(limit: 2).claimedUpdateCount == 0)
            } else { #expect(try await receiptWorker.runOnce(limit: 2).claimedOperationCount == 0) }
            if path == "receipt" {
                struct Fence: UserShardRouteFencing {
                    let database: any Database
                    func withCurrentRoute<Result: Sendable>(for userID: UserID,
                        _ operation: @escaping @Sendable (UserShardRoute, any Database) async throws -> Result) async throws -> Result {
                        try await database.transaction { transaction in
                            try await operation(.init(bucket: "user", observedRouterEpoch: 1), transaction)
                        }
                    }
                }
                let outbox = try PostgresUserStateEventOutbox(database: database)
                let projector = try RoutedUserStateEventProjector(routeFence: Fence(database: database),
                    registry: StaticUserShardStorageRegistry(locations: [.init(bucket: "user", database: userDatabase, schema: "im")]))
                let deliveryTime = now.addingTimeInterval(31)
                let leases = try await deliverUserStateEvents(outbox, projector: projector, now: deliveryTime, leaseDuration: 30, limit: 100)
                let candidates = leases.filter { $0.event.kind == .directReadReceipt }
                #expect(candidates.count == 4)
                struct SyncPayloadRow: Decodable { let payload: Data }
                let receiptRows = try await userSQL.raw("""
                    SELECT payload FROM im.user_sync_log WHERE projection_kind = 'direct_read_receipt'
                    """).all(decoding: SyncPayloadRow.self)
                #expect(receiptRows.count == 4)
                #expect(try receiptRows.allSatisfy {
                    let receipt = try IMPersonalSyncPayload(serializedBytes: $0.payload).directReadReceipt
                    return !receipt.isVisible && receipt.readThroughRoomSequence == 0
                })
                #expect(try await count("im.user_state_event_outbox WHERE projection_kind = 'direct_read_receipt' AND state = 'delivered'", on: sql) == 4)
            }
        }
    }

    @Test("Invite response states and existing-member submissions agree with the persisted expiry",
          arguments: ["active", "exhausted", "revoked"], 0..<6)
    func inviteResponseExpiryPrecision(state: String, boundary: Int) async throws {
        try await withSeededRoom { database, sql in
            let epoch = Date(timeIntervalSince1970: 946_684_800)
            let offsets: [Double] = [0.000001, -0.00000125, -0.000001, 0.00000125, 0.00000225, -0.00000225]
            let deadlines: [Double] = [0.00000125, -0.00000125, 0.00000125, 0.00000125, 0.00000125, -0.00000125]
            let expires = epoch.addingTimeInterval(deadlines[boundary])
            let base = expires.addingTimeInterval(-300), now = epoch.addingTimeInterval(offsets[boundary])
            try await sql.raw("UPDATE im.room_memberships SET role = 'owner' WHERE user_id = \(bind: senderUUID)").run()
            let store = PostgresGroupInvitationStore(database: database)
            let request = GroupInviteCreatePersistenceRequest(inviteID: .init(uuid: UUID()), roomID: roomID, actorUserID: senderID, operationID: .init(uuid: UUID()), tokenDigest: Data(repeating: 0x61, count: 32), requestedLifetimeSeconds: 300, expiresAt: expires, maximumApprovedUses: 1, maximumActiveInvitesPerRoom: 20, createdAt: base)
            #expect(try await store.create(request).state == .active)
            if state == "revoked" { try await store.revoke(inviteID: request.inviteID, roomID: roomID, actorUserID: senderID, operationID: .init(uuid: UUID()), now: base.addingTimeInterval(1)) }
            if state == "exhausted" { try await sql.raw("UPDATE im.group_invite_links SET approved_use_count = maximum_approved_uses").run() }
            let live = try #require(try await sql.raw("SELECT expires_at > \(bind: now) AS exists FROM im.group_invite_links").first(decoding: ExistsRow.self)).exists
            let expected: GroupInviteState = state == "revoked" ? .revoked : !live ? .expired : state == "exhausted" ? .exhausted : .active
            let before = try #require(try await sql.raw("SELECT to_jsonb(i)::text AS value FROM im.group_invite_links i").first(decoding: StringValueRow.self)).value
            let replay = try await store.create(request.evaluated(at: now))
            #expect(replay.state == expected)
            #expect(try await store.preflightCreation(request.evaluated(at: now)) == replay)
            let list = try await store.activeInvites(roomID: roomID, actorUserID: senderID, now: now)
            #expect(list.count == (live && state == "active" ? 1 : 0))
            #expect(list.allSatisfy { $0.state == .active })
            // An existing fixture member exercises normal submission response
            // mapping without adding a member or changing invitation capacity.
            let applicant = UserID(uuid: memberTwoUUID)
            let intent = try GroupInvitationOperationIntent(identity: .init(accountID: applicant, scope: .room(roomID),
                operation: .groupJoinRequest(.init(uuid: UUID()))),
                action: .submit(inviteID: request.inviteID, tokenDigest: request.tokenDigest, note: nil),
                confirmedUntilMilliseconds: UInt64(now.timeIntervalSince1970 * 1_000) + 120_000)
            let issuer = try GroupInviteSecretIssuer(rawKey: Data(repeating: 0x61, count: 32))
            let operations = invitationOperationPort(control: database, owner: database, issuer: issuer,
                capacityProfile: try forwardImportTestProfile(), now: { now })
            let admission = try await operations.admit(intent, invitationTestDeadline())
            if live && state == "active" {
                guard case .admitted(let context) = admission else { Issue.record("Expected live invite admission"); return }
                let quotaRequest = GroupJoinSubmissionPersistenceRequest(requestID: .init(uuid: UUID()), applicantUserID: applicant,
                    operationID: try .init(intent.identity.operation.rawOperationID), tokenDigest: request.tokenDigest, note: nil,
                    createdAt: now, maximumPendingRequestsPerApplicant: 20, maximumPendingRequestsPerInvite: 100)
                guard case .reserved(let quota) = try await PostgresGroupJoinQuotaStore(database: database)
                    .reserve(quotaRequest, roomID: roomID, inviteID: request.inviteID, now: now) else { throw GroupInvitationServiceError.corruptPersistenceState }
                let execution = GroupInvitationExecutionRequest(command: try .init(intent: intent, admission: context), quotaIntent: .init(domain: quota))
                guard case .receipt(let proof) = try await operations.submit(execution, invitationTestDeadline()) else { throw GroupInvitationServiceError.corruptPersistenceState }
                #expect(proof.validates(intent: intent) && proof.outcome == .rejected(.alreadyMember))
                #expect(try await operations.submit(execution, invitationTestDeadline()) == .receipt(proof))
                guard case .available(let preview) = try await store.preview(tokenDigest: request.tokenDigest, applicantUserID: applicant, now: now) else { throw GroupInvitationServiceError.corruptPersistenceState }
                #expect(preview.inviteID == request.inviteID && preview.isAlreadyMember)
                #expect(preview.expiresAt == replay.expiresAt)
            } else { #expect(admission == .currentUnavailable(.inviteUnavailable)) }
            if state == "revoked" {
                for time in [Double.nan, .infinity] {
                    #expect(try await store.create(request.evaluated(at: Date(timeIntervalSince1970: time))) == replay)
                    #expect(try await store.preflightCreation(request.evaluated(at: Date(timeIntervalSince1970: time))) == replay)
                }
            }
            #expect(try await sql.raw("SELECT to_jsonb(i)::text AS value FROM im.group_invite_links i").first(decoding: StringValueRow.self)?.value == before)
            #expect(try await count("im.group_join_requests", on: sql) == 0)
            #expect(try await count("im.room_memberships", on: sql) == 3)
        }
    }

    @Test("Invite creation rejects deadlines that have already elapsed at database precision", arguments: 0..<6)
    func inviteCreationExpiryPrecision(boundary: Int) async throws {
        try await withSeededRoom { database, sql in
            let epoch = Date(timeIntervalSince1970: 946_684_800)
            let offsets: [Double] = [0.000001, -0.0000015, -0.000001, 0.00000125, 0.00000225, -0.00000225]
            let deadlines: [Double] = [0.00000125, -0.00000125, 0.00000125, 0.00000125, 0.00000125, -0.00000125]
            let expires = epoch.addingTimeInterval(deadlines[boundary])
            let base = expires.addingTimeInterval(-300), now = epoch.addingTimeInterval(offsets[boundary])
            try await sql.raw("UPDATE im.room_memberships SET role = 'owner' WHERE user_id = \(bind: senderUUID)").run()
            let store = PostgresGroupInvitationStore(database: database)
            let request = GroupInviteCreatePersistenceRequest(inviteID: .init(uuid: UUID()), roomID: roomID, actorUserID: senderID, operationID: .init(uuid: UUID()), tokenDigest: Data(repeating: 0x62, count: 32), requestedLifetimeSeconds: 300, expiresAt: expires, maximumApprovedUses: 1, maximumActiveInvitesPerRoom: 20, createdAt: base, evaluatedAt: now)
            let live = try #require(try await sql.raw("SELECT \(bind: expires)::timestamptz > \(bind: now)::timestamptz AS exists").first(decoding: ExistsRow.self)).exists
            if live {
                #expect(try await store.preflightCreation(request) == nil)
                let created = try await store.create(request)
                #expect(created.state == .active)
                #expect(try await store.activeInvites(roomID: roomID, actorUserID: senderID, now: now) == [created])
                #expect(try await store.create(request) == created)
            } else {
                for _ in 0..<2 {
                    await #expect(throws: GroupInvitationServiceError.creationExpired) { try await store.preflightCreation(request) }
                    await #expect(throws: GroupInvitationServiceError.creationExpired) { try await store.create(request) }
                    #expect(try await count("im.group_invite_links", on: sql) == 0)
                }
                // A corrected attempt clock can still commit the original operation.
                #expect(try await store.preflightCreation(request.evaluated(at: base)) == nil)
                #expect(try await store.create(request.evaluated(at: base)).state == .active)
            }
            #expect(try await count("im.group_invite_links", on: sql) == 1)
            #expect(try await sql.raw("SELECT COUNT(*) AS value FROM im.group_invite_links WHERE expires_at = \(bind: expires) AND created_at = \(bind: base)").first(decoding: CountRow.self)?.value == 1)
        }
    }

    @Test("Forward media deadlines agree with PostgreSQL precision across export and import transitions",
          arguments: ["export", "claim", "retry-due", "copy", "complete", "reject", "retry"], 0..<6)
    func forwardMediaDeadlinePrecision(path: String, boundary: Int) async throws {
        try await withForwardOwnerDatabases(mode: .standard) { sourceDB, targetDB, sourceSQL, targetSQL, targetRoom in
            let epoch = Date(timeIntervalSince1970: 946_684_800)
            let base = epoch.addingTimeInterval(-10)
            let offsets: [Double] = [0.000001, -0.00000125, -0.000001, 0.00000125, 0.00000225, -0.00000225]
            let deadlineMicros: [Int64] = [1, -1, 1, 1, 1, -1]
            let now = epoch.addingTimeInterval(offsets[boundary])
            let deadline = deadlineMicros[boundary]
            let media = MediaID(uuid: UUID())
            try await sourceSQL.raw("INSERT INTO im.media_objects (media_id, owner_user_id, content_type, byte_count, state, upload_session_id, expires_at, state_updated_at, created_at) VALUES (\(bind: media.uuidValue!), \(bind: senderUUID), 'text/plain', 42, 'available', \(bind: UUID()), \(bind: base.addingTimeInterval(600)), \(bind: base), \(bind: base))").run()
            let resourceRoot = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: resourceRoot) }
            let resource = try ConcurrentMediaResourceFixture(root: resourceRoot, now: { base })
            try await resource.seedPlacement(mediaID: media.uuidValue!, roomID: roomID,
                bytes: Data(repeating: 7, count: 42), sql: sourceSQL, now: base)
            let profile = try forwardImportTestProfile(), limits = try MessageCommandLimits(maxUTF8Bytes: 64)
            let sender = SendMessageService(store: PolicyAuthorizedTestWriteStore(database: sourceDB, controlDatabase: sourceDB,
                store: PostgresRoomWriteStore(database: sourceDB), shardID: "room-a", epoch: 0), capacityProfile: profile, limits: limits, now: { base })
            guard case .accepted(let message) = try await sender.send(.init(roomID: roomID, actorUserID: senderID, clientMessageID: .init(uuid: UUID()), text: "forward deadline", media: [.init(mediaID: media)])) else { throw CancellationError() }
            let exporter = PostgresForwardExportStore(database: sourceDB)
            let operation = MessageForwardOperationID(uuid: UUID())
            func prepare(_ time: Date) async throws -> ForwardExport {
                try await exporter.prepare(actorUserID: .init(uuid: memberTwoUUID), operationID: operation,
                    source: .init(roomID: roomID, messageID: message.messageID, revision: .init(1)),
                    sourceRoute: .init(shardID: "room-a", epoch: 0), targetRoomID: targetRoom,
                    targetRoute: .init(shardID: "room-b", epoch: 0), now: time)
            }
            let live = try #require(try await sourceSQL.raw("SELECT (\(bind: epoch)::timestamptz + \(bind: deadline) * INTERVAL '1 microsecond') > \(bind: now) AS exists").first(decoding: ExistsRow.self)).exists
            if path == "export" {
                try await sourceSQL.raw("UPDATE im.media_objects SET expires_at = \(bind: epoch)::timestamptz + \(bind: deadline) * INTERVAL '1 microsecond'").run()
                // A bound message attachment outlives its original upload
                // deadline. Export preserves its identity on either side of it.
                let export = try await prepare(now)
                #expect(export.intent.media.map(\.mediaID) == [media.uuidValue!])
                for invalid in [Double.nan, .infinity] { #expect(try await prepare(Date(timeIntervalSince1970: invalid)) == export) }
                #expect(try await count("im.message_forward_exports", on: sourceSQL) == 1)
                #expect(try await count("im.message_forward_delivery_jobs", on: sourceSQL) == 1)
                #expect(try await count("im.media_objects WHERE state = 'available'", on: sourceSQL) == 1)
                #expect(try await sourceSQL.raw("SELECT COUNT(*) AS value FROM im.media_objects WHERE expires_at = \(bind: epoch)::timestamptz + \(bind: deadline) * INTERVAL '1 microsecond'").first(decoding: CountRow.self)?.value == 1)
                return
            }
            let export = try await prepare(base)
            let inbox = PostgresForwardInboxStore(database: targetDB)
            try await inbox.receive(export, now: base)
            let importer = try PostgresForwardMediaImportStore(database: targetDB, temporaryLifetime: 600)
            let old = try #require(try await importer.claim(exportID: export.intent.exportID, now: base, leaseDuration: 30))
            // Persist a real verified output before isolating the database lease transitions.
            let copier = try ResourceForwardMediaCopier(sourceDatabases: ["room-a": sourceDB], target: importer,
                registry: resource.registry, maximumBytes: 1024,
                allocate: { _ in try resource.storage.allocate() }, now: { base })
            let receipt = try await copier.copy(old)
            #expect(try await importer.recordCopied(old, receipt: receipt, now: base))
            if path == "retry-due" {
                #expect(try await importer.retry(old, disposition: .retry(at: epoch), now: base))
                try await targetSQL.raw("UPDATE im.message_forward_media_imports SET next_attempt_at = \(bind: epoch)::timestamptz + \(bind: deadline) * INTERVAL '1 microsecond'").run()
            } else {
                try await targetSQL.raw("UPDATE im.message_forward_media_imports SET lease_expires_at = \(bind: epoch)::timestamptz + \(bind: deadline) * INTERVAL '1 microsecond'").run()
            }
            func snapshot() async throws -> String {
                let row = try await targetSQL.raw("""
                    SELECT jsonb_build_object(
                        'inbox', (SELECT jsonb_agg(to_jsonb(r) ORDER BY export_id) FROM im.message_forward_inbox r),
                        'bindings', (SELECT jsonb_agg(to_jsonb(r) ORDER BY export_id, ordinal) FROM im.message_forward_inbox_media r),
                        'imports', (SELECT jsonb_agg(to_jsonb(r) ORDER BY export_id, ordinal) FROM im.message_forward_media_imports r),
                        'media', (SELECT jsonb_agg(to_jsonb(r) ORDER BY media_id) FROM im.media_objects r)
                    )::text AS value
                    """).first(decoding: StringValueRow.self)
                return try #require(row).value
            }
            let before = try await snapshot()
            var replacement: ForwardMediaImportLease?
            var completed = false
            if path == "claim" || path == "retry-due" {
                replacement = try await importer.claim(exportID: export.intent.exportID, now: now, leaseDuration: 30)
                #expect((replacement != nil) == !live)
                if live { #expect(try await snapshot() == before) }
            } else {
                let applied: Bool
                switch path {
                case "copy": applied = try await importer.recordCopied(old, receipt: receipt, now: now)
                case "complete": applied = try await importer.complete(old, receipt: receipt, result: .passed, now: now)
                case "reject": applied = try await importer.reject(old, now: now)
                default: applied = try await importer.retry(old, disposition: .retry(at: now), now: now)
                }
                #expect(applied == live)
                if !live { #expect(try await snapshot() == before) }
                if live && path == "reject" {
                    #expect(try await inbox.status(exportID: export.intent.exportID) == .rejected(code: "MEDIA_UNAVAILABLE"))
                    #expect(try await count("im.media_objects WHERE state = 'failed'", on: targetSQL) == 1)
                    #expect(try await count("im.messages", on: targetSQL) == 0)
                    return
                }
                completed = live && path == "complete"
            }
            let recoveredAt = now.addingTimeInterval(1)
            if !completed {
                if replacement == nil { replacement = try await importer.claim(exportID: export.intent.exportID, now: recoveredAt, leaseDuration: 30) }
                let lease = try #require(replacement)
                #expect(lease.targetMediaID == old.targetMediaID && lease.targetUploadSessionID == old.targetUploadSessionID)
                #expect(lease.claimToken != old.claimToken && lease.attempt == 2)
                let held = try await snapshot()
                #expect(try await importer.recordCopied(old, receipt: receipt, now: recoveredAt) == false)
                #expect(try await importer.complete(old, receipt: receipt, result: .passed, now: recoveredAt) == false)
                #expect(try await snapshot() == held)
                #expect(try await importer.recordCopied(lease, receipt: receipt, now: recoveredAt))
                #expect(try await importer.complete(lease, receipt: receipt, result: .passed, now: recoveredAt))
            }
            #expect(try await count("im.message_forward_media_imports WHERE state = 'ready' AND claim_token IS NULL AND lease_expires_at IS NULL", on: targetSQL) == 1)
            #expect(try await count("im.media_objects WHERE state = 'available'", on: targetSQL) == 1)
            let ready = try await snapshot()
            #expect(try await importer.complete(old, receipt: receipt, result: .passed, now: Date(timeIntervalSince1970: .nan)) == false)
            #expect(try await snapshot() == ready)
            let accepted = try await PolicyAuthorizedTestWriteStore(database: targetDB, controlDatabase: sourceDB,
                store: PostgresRoomWriteStore(database: targetDB), shardID: "room-b", epoch: 0).importForwardExport(export, capacityProfile: profile, limits: limits, identifiers: AcceptanceIDFactory().make(at: recoveredAt), now: recoveredAt)
            guard case .accepted = accepted else { throw CancellationError() }
            #expect(try await count("im.messages", on: targetSQL) == 1)
            #expect(try await count("im.message_media_references", on: targetSQL) == 1)
        }
    }

}

private struct MentionWakeAssertionRow: Decodable {
    let targetDeviceID: UUID
    let targetUserID: UUID
    let campaignID: String
    let state: String
    enum CodingKeys: String, CodingKey {
        case targetDeviceID = "target_device_id", targetUserID = "target_user_id"
        case campaignID = "campaign_id", state
    }
}
