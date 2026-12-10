import Foundation
import SQLKit
import FluentKit
import Testing
import IMCore
import IMActorContracts
import IMServerContracts
import IMServerApplication
@testable import IMServerInfrastructure

@Suite("Committed room subscription source", .serialized)
struct PostgresRoomSubscriptionSourceTests {
    @Test("snapshot and log page each issue one statement with no transaction controls",
          .enabled(if: ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1"))
    func committedCutsUseOneStatement() async throws {
        try await withSubscriptionSourceDatabase { database, sql, schema, activations in
            let room = RoomID(uuid: UUID()), user = UserID(uuid: UUID())
            let (activation, lifetime) = try await activations.activate(room)
            try await sql.raw("INSERT INTO \(unsafeRaw: schema).rooms(room_id,room_shard_id,capacity_profile_id) VALUES(\(bind: room.uuidValue!),'source','standard')").run()
            try await sql.raw("INSERT INTO \(unsafeRaw: schema).room_memberships(room_id,user_id,joined_revision) VALUES(\(bind: room.uuidValue!),\(bind: user.uuidValue!),0)").run()
            let observations = DatabaseLoanObservationRegistry()
            let loan = observations.make(source: .query, at: .now)
            loan.granted(at: .now); loan.driverEntered()
            defer { loan.finish() }
            let observed = observeBorrowedDatabase(database, observation: loan)
            let source = try PostgresRoomSubscriptionSource(database: observed,
                activation: activation, lifetime: lifetime, schema: schema)
            let snapshot = try await source.snapshot(roomID: room, owner: activation.owner, trackedUserIDs: [user])
            #expect(snapshot.members.first?.authorized == true)
            #expect(observations.snapshot()[.query]?.sqlPhases[.other]?.count == 1)
            let page = try await source.read(roomID: room, owner: activation.owner,
                afterRoomSequence: 0, trackedUserIDs: [user], limit: 64)
            #expect(page.highWatermark == 0 && page.records.isEmpty)
            #expect(observations.snapshot()[.query]?.sqlPhases[.other]?.count == 2)
            #expect(observations.snapshot()[.query]?.sqlPhases[.transactionControl]?.count == 0)
            try await sql.raw("UPDATE \(unsafeRaw: schema).rooms SET owner_epoch=owner_epoch+1 WHERE room_id=\(bind: room.uuidValue!)").run()
            await #expect(throws: RoomActorStateError.ownerChanged) {
                try await source.snapshot(roomID: room, owner: activation.owner, trackedUserIDs: [user])
            }
            #expect(observations.snapshot()[.query]?.sqlPhases[.other]?.count == 3)
        }
    }

    @Test("single-statement loan deadline closes and joins the actual query",
          .enabled(if: ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1"))
    func statementDeadlineSettlesPhysicalQuery() async throws {
        try await withSubscriptionSourceDatabase { database, sql, schema, activations in
            let room = RoomID(uuid: UUID())
            let (activation, lifetime) = try await activations.activate(room)
            try await sql.raw("INSERT INTO \(unsafeRaw: schema).rooms(room_id,room_shard_id,capacity_profile_id) VALUES(\(bind: room.uuidValue!),'source','standard')").run()
            let source = try PostgresRoomSubscriptionSource(database: database,
                activation: activation, lifetime: lifetime, schema: schema)
            await #expect(throws: RoomCallFailure.notAccepted(.deadlineExceeded)) {
                try await RoomSQLDeadline.withDeadline(.now + .milliseconds(50)) {
                    try await source.withReadConnection { sql in
                        try await sql.raw("SELECT pg_sleep(10)").run()
                    }
                }
            }
            let snapshot = try await source.snapshot(roomID: room, owner: activation.owner, trackedUserIDs: [])
            #expect(snapshot.highWatermark == 0)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1"))
    func compactHistoryUsesBoundedIndexAndMergesRoomOrder() async throws {
        try await withSubscriptionSourceDatabase { database, sql, schema, activations in
            let room = UUID(), user = UUID()
            try await sql.raw("INSERT INTO \(unsafeRaw: schema).rooms(room_id,room_shard_id,capacity_profile_id,room_sequence) VALUES(\(bind: room),'source','standard',10002)").run()
            try await sql.raw("INSERT INTO \(unsafeRaw: schema).room_memberships(room_id,user_id,joined_revision) VALUES(\(bind: room),\(bind: user),0)").run()
            try await sql.raw("""
                INSERT INTO \(unsafeRaw: schema).messages
                    (message_id,room_id,room_sequence,timeline_sequence,sender_user_id,client_message_id,
                     text_body,created_at,accepted_event_id,accepted_event_storage,accepted_membership_revision)
                SELECT gen_random_uuid(),\(bind: room),n,n,\(bind: user),gen_random_uuid(),
                    'history',now(),gen_random_uuid(),'message_row',0
                FROM generate_series(1,10000) n
                """).run()
            let mutedPayload = try TestWirePayloads.roomMemberMutedData(roomID: room, roomSequence: 10001)
            let acceptedMessageID = UUID()
            let acceptedPayload = try TestWirePayloads.roomAcceptedData(
                roomID: room,
                messageID: acceptedMessageID,
                roomSequence: 10002,
                timelineSequence: 10002,
                senderUserID: user
            )
            try await sql.raw("""
                INSERT INTO \(unsafeRaw: schema).room_events
                    (event_id,room_id,room_sequence,event_type,message_id,message_revision,payload,committed_membership_revision,created_at)
                VALUES (gen_random_uuid(),\(bind: room),10001,'member.muted',NULL,NULL,\(bind: mutedPayload),0,now()),
                       (gen_random_uuid(),\(bind: room),10002,'message.accepted',\(bind: acceptedMessageID),1,\(bind: acceptedPayload),0,now())
                """).run()
            try await sql.raw("ANALYZE \(unsafeRaw: schema).messages").run()
            try await sql.raw("ANALYZE \(unsafeRaw: schema).room_events").run()
            let (activation, lifetime) = try await activations.activate(RoomID(uuid: room))
            let source = try PostgresRoomSubscriptionSource(database: database, activation: activation, lifetime: lifetime, schema: schema)
            for (after, limit, expected) in [(Int64(0),64,Array(Int64(1)...64)),(9998,4,[9999,10000,10001,10002]),(10000,2,[10001,10002])] {
                let query = source.readQuery(room: room, users: [user], after: after, limit: limit)
                let rows = try await sql.raw(query).all()
                #expect(try rows.map { try $0.decode(column: "room_sequence", as: Int64.self) } == expected)
                let encoded = try #require(try await sql.raw("EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) \(query)").first())
                    .decode(column: "QUERY PLAN", as: String.self)
                let roots = try #require(JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? [[String: Any]])
                var foundIndex = false
                func check(_ node: [String: Any]) {
                    if node["Index Name"] as? String == "messages_room_log_candidates_idx",
                       (node["Actual Loops"] as? Int ?? 0) > 0 {
                        foundIndex = true
                        #expect((node["Actual Rows"] as? Int ?? 0) <= limit)
                    }
                    if node["Relation Name"] as? String == "messages",
                       (node["Actual Loops"] as? Int ?? 0) > 0 {
                        #expect((node["Actual Rows"] as? Int ?? 0) <= limit)
                    }
                    for child in node["Plans"] as? [[String: Any]] ?? [] { check(child) }
                }
                check(try #require(roots.first?["Plan"] as? [String: Any]))
                #expect(foundIndex)
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1"))
    func largeGroupSnapshotIncludesEveryTrackedOnlineMember() async throws {
        try await withSubscriptionSourceDatabase { database, sql, schema, activations in
            let room = RoomID(uuid: UUID())
            let users = (0..<GroupCapacityPolicy.largeMaximumMembers).map { _ in UUID() }
            let tracked = Set(users.map { UserID(uuid: $0) })
            let (activation, lifetime) = try await activations.activate(room)
            try await sql.raw("INSERT INTO \(unsafeRaw: schema).rooms(room_id,room_shard_id,capacity_profile_id,room_kind,capacity_class) VALUES(\(bind: room.uuidValue!),'source','standard','group','large')").run()
            try await sql.raw("INSERT INTO \(unsafeRaw: schema).room_memberships(room_id,user_id,joined_revision) SELECT \(bind: room.uuidValue!),user_id,0 FROM unnest(\(bind: users)::uuid[]) members(user_id)").run()
            let source = try PostgresRoomSubscriptionSource(database: database, activation: activation, lifetime: lifetime, schema: schema)
            let snapshot = try await source.snapshot(roomID: room, owner: activation.owner, trackedUserIDs: tracked)
            #expect(snapshot.members.count == users.count)
            #expect(Set(snapshot.members.map(\.userID)) == tracked)
            #expect(snapshot.members.allSatisfy { $0.authorized && $0.memberRevision == 0 })
        }
    }
    @Test(.enabled(if: ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1"))
    func retirementDuringReadCutIsRejectedByFreshProof() async throws {
        try await withSubscriptionSourceDatabase { database, sql, schema, activations in
            let room = RoomID(uuid: UUID())
            let (activation, lifetime) = try await activations.activate(room)
            try await sql.raw("INSERT INTO \(unsafeRaw: schema).rooms(room_id,room_shard_id,capacity_profile_id) VALUES(\(bind: room.uuidValue!),'source','standard')").run()
            let source = try PostgresRoomSubscriptionSource(database: database, activation: activation, lifetime: lifetime, schema: schema)
            let cut = SubscriptionReadGate(), resume = SubscriptionReadGate()
            let reader = Task {
                try await source.withReadConnection { tx in
                    await cut.signal(); await resume.wait()
                    // The read cut can finish its SQL, but its native pin
                    // must reject publication after Host withdrawal.
                    let rows = try await tx.raw("SELECT room_id FROM \(unsafeRaw: schema).rooms WHERE room_id=\(bind: room.uuidValue!)").all()
                    return rows.count
                }
            }
            await cut.wait()
            do {
                let draining = await activations.drain(deadline: .now + .milliseconds(20))
                #expect(!draining.completed && draining.proof == nil)
                await resume.signal()
                await #expect(throws: RoomCallFailure.notAccepted(.staleActivation)) { try await reader.value }
            } catch {
                await resume.signal(); _ = try? await reader.value; throw error
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1"))
    func snapshotAndPageDoNotWaitForRoomWriteFence() async throws {
        try await withSubscriptionSourceDatabase { database, sql, schema, activations in
            let room = RoomID(uuid: UUID()), user = UserID(uuid: UUID())
            let (activation, lifetime) = try await activations.activate(room)
            try await sql.raw("INSERT INTO \(unsafeRaw: schema).rooms(room_id,room_shard_id,capacity_profile_id) VALUES(\(bind: room.uuidValue!),'source','standard')").run()
            try await sql.raw("INSERT INTO \(unsafeRaw: schema).room_memberships(room_id,user_id,joined_revision) VALUES(\(bind: room.uuidValue!),\(bind: user.uuidValue!),0)").run()
            let source = try PostgresRoomSubscriptionSource(database: database, activation: activation, lifetime: lifetime, schema: schema)
            let locked = SubscriptionReadGate(), release = SubscriptionReadGate()
            let writer = Task {
                try await database.transaction { transaction in
                    let tx = try #require(transaction as? any SQLDatabase)
                    try await requireRoomActivation(token: activation, sql: tx, schema: schema)
                    // Change both authorization and head while retaining the
                    // write fence: readers must see both old committed values.
                    try await tx.raw("UPDATE \(unsafeRaw: schema).room_memberships SET left_revision=1 WHERE room_id=\(bind: room.uuidValue!)").run()
                    try await tx.raw("UPDATE \(unsafeRaw: schema).rooms SET room_sequence=1,membership_revision=1 WHERE room_id=\(bind: room.uuidValue!)").run()
                    await locked.signal(); await release.wait()
                }
            }
            await locked.wait()
            do {
                let snapshot = try await source.snapshot(roomID: room, owner: activation.owner, trackedUserIDs: [user])
                #expect(snapshot.highWatermark == 0 && snapshot.membershipRevision == 0)
                #expect(snapshot.members.first?.authorized == true)
                let page = try await source.read(roomID: room, owner: activation.owner, afterRoomSequence: 0, trackedUserIDs: [user], limit: 64)
                #expect(page.highWatermark == 0 && page.records.isEmpty)

                await release.signal(); try await writer.value
            } catch {
                await release.signal(); _ = try? await writer.value; throw error
            }
            let updated = try await source.snapshot(roomID: room, owner: activation.owner, trackedUserIDs: [user])
            #expect(updated.highWatermark == 1 && updated.membershipRevision == 1)
            #expect(updated.members.first?.authorized == false)
            try await sql.raw("UPDATE \(unsafeRaw: schema).rooms SET owner_epoch=owner_epoch+1 WHERE room_id=\(bind: room.uuidValue!)").run()

            await #expect(throws: RoomActorStateError.ownerChanged) {
                try await source.read(roomID: room, owner: activation.owner, afterRoomSequence: 1, trackedUserIDs: [user], limit: 64)
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1"))
    func ordinaryMessageQueryDoesNotExecutePerViewerMembershipJoins() async throws {
        try await withSubscriptionSourceDatabase { database, sql, schema, activations in
            let room = UUID(), users = (0..<32).map { _ in UUID() }
            try await sql.raw("INSERT INTO \(unsafeRaw: schema).rooms(room_id,room_shard_id,capacity_profile_id,room_sequence) VALUES(\(bind: room),'source','standard',32)").run()
            try await sql.raw("INSERT INTO \(unsafeRaw: schema).room_memberships(room_id,user_id,joined_revision) SELECT \(bind: room),user_id,0 FROM unnest(\(bind: users)::uuid[]) users(user_id)").run()
            let samplePayload = try TestWirePayloads.roomAcceptedData(roomID: room, roomSequence: 1, timelineSequence: 1)
            try await sql.raw("""
                INSERT INTO \(unsafeRaw: schema).room_events(event_id,room_id,room_sequence,event_type,message_id,message_revision,payload,committed_membership_revision,created_at)
                SELECT gen_random_uuid(),\(bind: room),sequence,'message.accepted',
                    gen_random_uuid(),1,\(bind: samplePayload),0,now()
                FROM generate_series(1,32) sequence
                """).run()
            let (activation, lifetime) = try await activations.activate(RoomID(uuid: room))
            let source = try PostgresRoomSubscriptionSource(database: database, activation: activation, lifetime: lifetime, schema: schema)
            let query = source.readQuery(room: room, users: users, after: 0, limit: 64)
            let plan = try await sql.raw("EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT) \(query)").all()
                .map { try $0.decode(column: "QUERY PLAN", as: String.self) }.joined(separator: "\n")
            let membershipScans = plan.split(separator: "\n").filter {
                $0.contains(" on room_memberships ") || $0.contains(" on \(schema).room_memberships ")
            }
            #expect(plan.contains("actual time"))
            // The production query contains control-only/historical branches,
            // but PostgreSQL must never execute their table scans for an
            // ordinary-message page, regardless of the 32 tracked viewers.
            #expect(membershipScans.allSatisfy { $0.contains("never executed") })
            let page = try await source.read(roomID: RoomID(uuid: room), owner: try .init(shardID: "source", epoch: 0),
                afterRoomSequence: 0, trackedUserIDs: Set(users.map { UserID(uuid: $0) }), limit: 64)
            #expect(page.records.count == 32)
            #expect(page.records.allSatisfy { $0.membershipControl == nil && $0.recipientPolicy == .currentAuthorized })
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1"))
    func historicalControlsCompactMessagesAndOwnerFence() async throws {
        try await withSubscriptionSourceDatabase { database, sql, schema, activations in
            let room = UUID(), user = UUID(), other = UUID()
            let roomID = RoomID(uuid: room), userID = UserID(uuid: user), otherID = UserID(uuid: other)
            let owner = try RoomDataOwner(shardID: "source", epoch: 0)
            let (activation, lifetime) = try await activations.activate(RoomID(uuid: room))
            let source = try PostgresRoomSubscriptionSource(database: database, activation: activation, lifetime: lifetime, schema: schema)
            try await sql.raw("INSERT INTO \(unsafeRaw: schema).rooms(room_id,room_shard_id,capacity_profile_id) VALUES(\(bind: room),'source','standard')").run()
            try await sql.raw("INSERT INTO \(unsafeRaw: schema).room_memberships(room_id,user_id,joined_revision) VALUES(\(bind: room),\(bind: user),0),(\(bind: room),\(bind: other),0)").run()
            let tracked: Set<UserID> = [userID, otherID]
            let snapshot = try await source.snapshot(roomID: roomID, owner: owner, trackedUserIDs: tracked)
            #expect(snapshot.highWatermark == 0)

            #expect(snapshot.members.allSatisfy { $0.authorized && $0.memberRevision == 0 })
            // Commit remove/re-add/role change and their room-sequence facts
            // atomically. Reading the final memberships cannot replace these
            // intervening historical controls.
            try await database.transaction { transaction in
                let tx = try #require(transaction as? any SQLDatabase)
                try await tx.raw("UPDATE \(unsafeRaw: schema).room_memberships SET left_revision=1 WHERE room_id=\(bind: room) AND user_id=\(bind: user)").run()
                try await tx.raw("INSERT INTO \(unsafeRaw: schema).room_memberships(room_id,user_id,joined_revision,left_revision) VALUES(\(bind: room),\(bind: user),2,3),(\(bind: room),\(bind: user),3,NULL)").run()
                let mutedPayload = try TestWirePayloads.roomMemberMutedData(roomID: room, roomSequence: 1, actorUserID: other, targetUserID: user)
                let removePayload = try TestWirePayloads.roomMembershipChangedData(roomID: room, action: .remove, targetUserID: user, membershipRevision: 1, ownerUserID: other, roomSequence: 2)
                let addPayload = try TestWirePayloads.roomMembershipChangedData(roomID: room, action: .add, targetUserID: user, membershipRevision: 2, ownerUserID: other, roomSequence: 3)
                let rolePayload = try TestWirePayloads.roomMemberRoleChangedData(roomID: room, targetUserID: user, role: .admin, membershipRevision: 3, roomSequence: 4)
                try await tx.raw("""
                    INSERT INTO \(unsafeRaw: schema).room_events(event_id,room_id,room_sequence,event_type,payload,committed_membership_revision,created_at)
                    VALUES
                      (\(bind: UUID()),\(bind: room),1,'member.muted',\(bind: mutedPayload),0,now()),
                      (\(bind: UUID()),\(bind: room),2,'membership_changed',\(bind: removePayload),1,now()),
                      (\(bind: UUID()),\(bind: room),3,'membership_changed',\(bind: addPayload),2,now()),
                      (\(bind: UUID()),\(bind: room),4,'group.member_role_changed',\(bind: rolePayload),2,now())
                    """).run()
                try await tx.raw("""
                    INSERT INTO \(unsafeRaw: schema).messages(message_id,room_id,room_sequence,timeline_sequence,sender_user_id,client_message_id,text_body,created_at,accepted_event_id,accepted_event_storage,accepted_membership_revision)
                    VALUES(\(bind: UUID()),\(bind: room),5,5,\(bind: other),\(bind: UUID()),'compact body',now(),\(bind: UUID()),'message_row',3)
                    """).run()
                try await tx.raw("UPDATE \(unsafeRaw: schema).rooms SET room_sequence=5,timeline_sequence=5,membership_revision=3 WHERE room_id=\(bind: room)").run()
            }
            let page = try await source.read(roomID: roomID, owner: owner, afterRoomSequence: 0, trackedUserIDs: tracked, limit: 64)
            #expect(page.records.map { $0.event.roomSequence } == [1,2,3,4,5])
            #expect(page.records[0].membershipControl == nil && page.records[0].recipientPolicy == .currentAuthorized)
            #expect(page.records[1].membershipControl?.members.first { $0.userID == userID }?.authorized == false)
            let userStates = page.records.compactMap { $0.membershipControl?.members.first { $0.userID == userID } }
            #expect(userStates.map(\.memberRevision) == [1,2,3])
            #expect(userStates.map(\.authorized) == [false,true,true])
            #expect(!page.records[4].hasOnlineBody && page.records[4].event.payload.isEmpty)
            let relay = try RoomSubscriptionRelay.restored(from: snapshot, activation: activation)
            let gateway = GatewayRealtimeIdentity(nodeID: "gateway", serviceID: "realtime", incarnationID: UUID())
            let subscriptionID = UUID()
            try await relay.offer(.init(ownerEpoch: 0, inputSequence: 1,
                operation: .subscribe(gateway: gateway, userID: userID, memberRevision: 0,
                    subscriptionID: subscriptionID, generation: 1)))
            try await relay.offer(.init(ownerEpoch: 0, inputSequence: 2,
                operation: .subscribe(gateway: gateway, userID: otherID, memberRevision: 0,
                    subscriptionID: subscriptionID, generation: 1)))
            try await relay.ingest(page)
            #expect(await relay.committedSequence() == 5)
            let deliveries = await relay.pending(for: gateway)
            #expect(deliveries.contains { $0.payload == .revoke(userID: userID, memberRevision: 1) })
            #expect(deliveries.last?.payload == .head(highWatermark: 5))
            for delivery in deliveries {
                if case .event(let event, let members) = delivery.payload, event.roomSequence >= 2 {
                    #expect(!members.contains { $0.userID == userID })
                }
                if case .broadcast(let event) = delivery.payload {
                    #expect(delivery.deliverySequence > 1 && event.recipientUserIDs.isEmpty)
                }
            }
            let headOnly = try PostgresRoomSubscriptionSource(database: database, activation: activation, lifetime: lifetime, schema: schema, maximumOnlineBodyBytes: 1)
            let boundedPage = try await headOnly.read(roomID: roomID, owner: owner,
                afterRoomSequence: 0, trackedUserIDs: tracked, limit: 64)
            #expect(boundedPage.records.count == 5 && boundedPage.records.allSatisfy { !$0.hasOnlineBody })
            #expect(boundedPage.records[1].membershipControl?.members.first { $0.userID == userID }?.authorized == false)
            await #expect(throws: RoomSubscriptionSourceError.wrongOwner) {
                try await source.snapshot(roomID: roomID, owner: try .init(shardID: "other", epoch: 0), trackedUserIDs: tracked)
            }
            try await sql.raw("UPDATE \(unsafeRaw: schema).rooms SET log_trimmed_through_room_sequence=2 WHERE room_id=\(bind: room)").run()
            await #expect(throws: RoomSubscriptionSourceError.snapshotRequired) {
                try await source.read(roomID: roomID, owner: owner, afterRoomSequence: 0, trackedUserIDs: tracked, limit: 64)
            }
            try await sql.raw("INSERT INTO \(unsafeRaw: schema).room_events(event_id,room_id,room_sequence,event_type,payload,committed_membership_revision,created_at) VALUES(\(bind: UUID()),\(bind: room),6,'unknown.control','\\x01'::bytea,3,now())").run()
            try await sql.raw("UPDATE \(unsafeRaw: schema).rooms SET room_sequence=6 WHERE room_id=\(bind: room)").run()
            await #expect(throws: RoomSubscriptionSourceError.corruptPersistence) {
                try await source.read(roomID: roomID, owner: owner, afterRoomSequence: 5, trackedUserIDs: tracked, limit: 64)
            }
            // No row at sequence 7: never advance the consumed cursor to the
            // observed room high-water when committed facts are incomplete.
            try await sql.raw("UPDATE \(unsafeRaw: schema).rooms SET room_sequence=7 WHERE room_id=\(bind: room)").run()
            await #expect(throws: RoomSubscriptionSourceError.snapshotRequired) {
                try await source.read(roomID: roomID, owner: owner, afterRoomSequence: 6, trackedUserIDs: tracked, limit: 64)
            }
            let wrongActivation = RoomActivationToken(roomID: roomID, owner: owner,
                activationEpoch: try .init(activation.activationEpoch.rawValue + 1), host: activation.host)
            #expect(throws: RoomSubscriptionSourceError.wrongOwner) {
                try PostgresRoomSubscriptionSource(database: database, activation: wrongActivation,
                    lifetime: lifetime, schema: schema)
            }
            try await sql.raw("UPDATE \(unsafeRaw: schema).rooms SET owner_epoch=owner_epoch+1 WHERE room_id=\(bind: room)").run()
            await #expect(throws: RoomActorStateError.ownerChanged) {
                try await source.snapshot(roomID: roomID, owner: owner, trackedUserIDs: tracked)
            }

        }
    }
}

private actor SubscriptionReadGate {
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if signaled { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func signal() {
        signaled = true
        let pending = waiters; waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

private func withSubscriptionSourceDatabase(_ body: @escaping @Sendable (any Database, any SQLDatabase, String, NativeSubscriptionTestHost) async throws -> Void) async throws {
    try await withUserEventDatabase { database, sql, schema in
        try await sql.raw("CREATE TABLE \(unsafeRaw: schema).realtime_control_versions(topic_kind text NOT NULL,topic_id text NOT NULL,version bigint NOT NULL,membership_discovery_version bigint NOT NULL DEFAULT 0,session_control_version bigint NOT NULL DEFAULT 0,PRIMARY KEY(topic_kind,topic_id))").run()
        try await withNativeSubscriptionTestHost(shardID: "source") { activations in
            try await body(database, sql, schema, activations)
        }
    }
}
