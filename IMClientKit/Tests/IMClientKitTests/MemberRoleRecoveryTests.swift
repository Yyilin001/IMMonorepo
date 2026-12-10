import Foundation
import GRDB
import IMCore
import IMRealtimeProtocol
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Testing

@Suite("Member roles during room recovery")
struct MemberRoleRecoveryTests {
    private static let room = RoomID(uuid: UUID(uuidString: "ABCDEF00-0000-0000-0000-000000000801")!)
    private static let viewer = UserID(uuid: UUID(uuidString: "00000000-0000-0000-0000-000000000802")!)
    private static let member = UserID(uuid: UUID(uuidString: "ABCDEF00-0000-0000-0000-000000000803")!)

    @Test("member removal compares the target role rather than the viewer profile", arguments: [2, 4], [1, 10])
    func removalBehindViewerProfile(roleRevision: Int, viewerRevision: Int) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "member-role-recovery-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "client.sqlite")
        let binding = LocalInstallationBinding(value: UUID())
        let store = try GRDBLocalSyncStore(databaseURL: url, installationBinding: binding, userID: Self.viewer)
        let grant = try ClientSyncRecord(sequence: 1, sourceEventID: .init(uuid: UUID()), projectionKind: "membership",
            payload: Self.membership(user: Self.viewer, action: "add", revision: viewerRevision))
        _ = try await store.apply(.init(generation: 1, records: [grant], nextSyncToken: .init("grant"),
            receipt: .init("grant"), hasMore: false, capabilityProfile: "base"))
        let role = try ClientGroupEvent(sourceEventID: .init(uuid: UUID()), roomSequence: 1,
            projectionKind: "group_capability", payload: testRoomEventPayloadData([
                "event_type": "group.member_role_changed", "room_id": Self.room.rawValue.lowercased(),
                "target_user_id": Self.member.rawValue.lowercased(), "role": "admin", "membership_revision": roleRevision]))
        let removal = try ClientGroupEvent(sourceEventID: .init(uuid: UUID()), roomSequence: 2,
            projectionKind: "membership", payload: Self.membership(user: Self.member, action: "remove", revision: 3, isRoomEvent: true))
        _ = try await store.applyGroupEventPage(.init(roomID: Self.room, events: [role, removal], nextRoomSequence: 2, hasMore: false))
        #expect(try await store.databasePool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM group_member_roles") } == (roleRevision < 3 ? 0 : 1))
        #expect(try await store.roomProfile(roomID: Self.room)?.membershipRevision == UInt64(max(viewerRevision, 3)))
        #expect(try await store.groupEventCursor(roomID: Self.room) == 2)
        // A personal snapshot must preserve the already recovered room state,
        // including the absence of a removed member's role.
        let manifest = try await Self.importSnapshot(store, items: [.init(
            key: .init(projectionKind: "room", entityKey: Self.room.rawValue),
            sourceEventID: grant.sourceEventID, sequence: 1, payload: grant.payload)])
        try await store.prepareSnapshotActivation(manifest)
        try await store.activateAcknowledgedSnapshot(manifest)
        #expect(try await store.databasePool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM group_member_roles") } == (roleRevision < 3 ? 0 : 1))
        #expect(try await store.groupEventCursor(roomID: Self.room) == 2)
        try await store.close()
        let reopened = try GRDBLocalSyncStore(databaseURL: url, installationBinding: binding, userID: Self.viewer)
        #expect(try await reopened.databasePool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM group_member_roles") } == (roleRevision < 3 ? 0 : 1))
        if roleRevision < 3 {
            let stale = try ClientGroupEvent(sourceEventID: .init(uuid: UUID()), roomSequence: 3,
                projectionKind: "group_capability", payload: role.payload)
            let conflictingPage = try ClientGroupEventPage(roomID: Self.room, events: [stale], nextRoomSequence: 3, hasMore: false)
            await #expect(throws: ClientProjectionError.invalidMessagePayload) { try await reopened.applyGroupEventPage(conflictingPage) }
            #expect(try await reopened.groupEventCursor(roomID: Self.room) == 2)
            let older = try ClientGroupEvent(sourceEventID: .init(uuid: UUID()), roomSequence: 3,
                projectionKind: "group_capability", payload: testRoomEventPayloadData([
                    "event_type": "group.member_role_changed", "room_id": Self.room.rawValue.lowercased(),
                    "target_user_id": Self.member.rawValue.lowercased(), "role": "admin", "membership_revision": 1]))
            _ = try await reopened.applyGroupEventPage(.init(roomID: Self.room, events: [older], nextRoomSequence: 3, hasMore: false))
            #expect(try await reopened.databasePool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM group_member_roles") } == 0)
        }
        try await reopened.close()
    }

    @Test("role payload must match its room envelope and domain", arguments: ["room", "sequence", "owner", "conflict"])
    func rejectsInvalidRole(scenario: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "member-role-invalid-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try GRDBLocalSyncStore(databaseURL: directory.appending(path: "client.sqlite"),
            installationBinding: .init(value: UUID()), userID: Self.viewer)
        var payload: [String: Any] = ["event_type": "group.member_role_changed", "room_id": Self.room.rawValue,
            "target_user_id": Self.member.rawValue, "role": "admin", "membership_revision": 2, "room_sequence": 1]
        func event(_ payload: [String: Any], sequence: UInt64) throws -> ClientGroupEvent {
            try .init(sourceEventID: .init(uuid: UUID()), roomSequence: sequence,
                projectionKind: "group_capability", payload: testRoomEventPayloadData(payload))
        }
        var sequence: UInt64 = 1
        if scenario == "conflict" {
            _ = try await store.applyGroupEventPage(.init(roomID: Self.room,
                events: [event(payload, sequence: 1)], nextRoomSequence: 1, hasMore: false))
            sequence = 2; payload["role"] = "member"; payload["room_sequence"] = 2
        } else if scenario == "room" {
            payload["room_id"] = RoomID(uuid: UUID()).rawValue
        } else if scenario == "sequence" {
            payload["room_sequence"] = 2
        } else { payload["role"] = "owner" }
        let page = try ClientGroupEventPage(roomID: Self.room, events: [event(payload, sequence: sequence)],
            nextRoomSequence: sequence, hasMore: false)
        await #expect(throws: ClientProjectionError.invalidMessagePayload) { try await store.applyGroupEventPage(page) }
        #expect(try await store.groupEventCursor(roomID: Self.room) == (scenario == "conflict" ? 1 : 0))
        let roles = try await store.databasePool.read { try String.fetchAll($0, sql: "SELECT role FROM group_member_roles") }
        #expect(roles == (scenario == "conflict" ? ["admin"] : []))
        try await store.close()
    }

    @Test("member add/remove fences old roles and permits a later role", arguments: ["add", "remove"])
    func memberVersionSurvivesRestart(action: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "member-version-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "client.sqlite")
        let binding = LocalInstallationBinding(value: UUID())
        let store = try GRDBLocalSyncStore(databaseURL: url, installationBinding: binding, userID: Self.viewer)
        func role(_ revision: Int, _ sequence: UInt64) throws -> ClientGroupEvent {
            try .init(sourceEventID: .init(uuid: UUID()), roomSequence: sequence, projectionKind: "group_capability",
                payload: testRoomEventPayloadData(["event_type": "group.member_role_changed",
                    "room_id": Self.room.rawValue, "target_user_id": Self.member.rawValue,
                    "role": "admin", "membership_revision": revision]))
        }
        let change = try ClientGroupEvent(sourceEventID: .init(uuid: UUID()), roomSequence: 2,
            projectionKind: "membership", payload: Self.membership(user: Self.member, action: action, revision: 3, isRoomEvent: true))
        _ = try await store.applyGroupEventPage(.init(roomID: Self.room, events: [role(2, 1), change], nextRoomSequence: 2, hasMore: false))
        #expect(try await store.databasePool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM group_member_roles") } == 0)
        try await store.close()
        let reopened = try GRDBLocalSyncStore(databaseURL: url, installationBinding: binding, userID: Self.viewer)
        _ = try await reopened.applyGroupEventPage(.init(roomID: Self.room, events: [role(1, 3)], nextRoomSequence: 3, hasMore: false))
        #expect(try await reopened.databasePool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM group_member_roles") } == 0)
        _ = try await reopened.applyGroupEventPage(.init(roomID: Self.room, events: [role(4, 4)], nextRoomSequence: 4, hasMore: false))
        #expect(try await reopened.databasePool.read { try Int64.fetchOne($0, sql: "SELECT membership_revision FROM group_member_roles") } == 4)
        // Revoking the viewer erases all room content, but retains the viewer's own revocation fence.
        let revoke = try ClientSyncRecord(sequence: 1, sourceEventID: .init(uuid: UUID()), projectionKind: "membership",
            payload: Self.membership(user: Self.viewer, action: "remove", revision: 5))
        _ = try await reopened.apply(.init(generation: 1, records: [revoke], nextSyncToken: .init("removed"),
            receipt: .init("removed"), hasMore: false, capabilityProfile: "base"))
        #expect(try await reopened.databasePool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM member_effects") } == 0)
        #expect(try await reopened.databasePool.read { try Int.fetchOne($0, sql: "SELECT is_member FROM room_membership_states") } == 0)
        try await reopened.close()
    }

    @Test("personal reset preserves member removals and rejects conflicting room replays", arguments: ["stale", "payload", "source", "sequence"])
    func snapshotMemberHistory(scenario: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "member-snapshot-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try GRDBLocalSyncStore(databaseURL: directory.appending(path: "client.sqlite"),
            installationBinding: .init(value: UUID()), userID: Self.viewer)
        let grant = try ClientSyncRecord(sequence: 1, sourceEventID: .init(uuid: UUID()), projectionKind: "membership",
            payload: Self.membership(user: Self.viewer, action: "add", revision: 1))
        _ = try await store.apply(.init(generation: 1, records: [grant], nextSyncToken: .init("grant"),
            receipt: .init("grant"), hasMore: false, capabilityProfile: "base"))
        let source = EventID(uuid: UUID())
        var payload: [String: Any] = ["event_type": "group.member_role_changed", "room_id": Self.room.rawValue,
            "target_user_id": Self.member.rawValue, "role": "admin", "membership_revision": 2]
        let role = try ClientGroupEvent(sourceEventID: source, roomSequence: 1,
            projectionKind: "group_capability", payload: testRoomEventPayloadData(payload))
        let removal = try ClientGroupEvent(sourceEventID: .init(uuid: UUID()), roomSequence: 2,
            projectionKind: "membership", payload: Self.membership(user: Self.member, action: "remove", revision: 3, isRoomEvent: true))
        _ = try await store.applyGroupEventPage(.init(roomID: Self.room, events: [role, removal], nextRoomSequence: 2, hasMore: false))
        if scenario == "payload" { payload["role"] = "member" }
        if scenario == "sequence" { payload["room_sequence"] = 3 }
        let manifest = try await Self.importSnapshot(store, items: [
            .init(key: .init(projectionKind: "room", entityKey: Self.room.rawValue), sourceEventID: grant.sourceEventID, sequence: 1, payload: grant.payload)
        ])
        try await store.prepareSnapshotActivation(manifest)
        try await store.activateAcknowledgedSnapshot(manifest)
        #expect(try await store.cursor()?.generation == 2)
        // Personal reset preserves both the role and its later removal from
        // the room log. Replaying its old role must not resurrect that member.
        let replay = try ClientGroupEvent(sourceEventID: scenario == "source" ? .init(uuid: UUID()) : source,
            roomSequence: 1, projectionKind: "group_capability", payload: testRoomEventPayloadData(payload))
        let page = try ClientGroupEventPage(roomID: Self.room, events: [replay], nextRoomSequence: 2, hasMore: false)
        let before = try await store.cursor()
        if scenario == "stale" {
            let result = try await store.applyGroupEventPageReportingChanges(page)
            #expect(result.insertedEventCount == 0)
        } else {
            await #expect(throws: ClientSyncError.invalidRecordOrdering) { try await store.applyGroupEventPage(page) }
        }
        #expect(try await store.cursor() == before)
        #expect(try await store.databasePool.read { try Int64.fetchOne($0, sql: "SELECT room_sequence FROM member_effects WHERE source_event_id = ?", arguments: [source.rawValue]) } == 1)
        #expect(try await store.databasePool.read { try String.fetchOne($0, sql: "SELECT action FROM member_effects WHERE room_id = ? AND user_id = ? ORDER BY membership_revision DESC LIMIT 1", arguments: [Self.room.rawValue, Self.member.rawValue]) } == "remove")
        #expect(try await store.groupEventCursor(roomID: Self.room) == 2)
        #expect(try await store.databasePool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM group_member_roles") } == 0)
        try await store.close()
    }

    // Sequence storage is checked during snapshot retention below. New role
    // reduction reads the membership revisions, not old transport positions.
    @Test("member reduction rejects noninteger history revisions without advancing", arguments:
        ["history", "membership_revision"], [1.5, Double(Int64.max)])
    func memberStorageTypes(location: String, value: Double) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "member-storage-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try GRDBLocalSyncStore(databaseURL: directory.appending(path: "client.sqlite"),
            installationBinding: .init(value: UUID()), userID: Self.viewer)
        func record(_ revision: Int) throws -> ClientGroupEvent {
            try .init(sourceEventID: .init(uuid: UUID()), roomSequence: UInt64(revision), projectionKind: "group_capability",
                payload: testRoomEventPayloadData(["event_type": "group.member_role_changed",
                    "room_id": Self.room.rawValue, "target_user_id": Self.member.rawValue,
                    "role": "admin", "membership_revision": revision, "room_sequence": revision]))
        }
        func applyRoomEvent(_ event: ClientGroupEvent) async throws {
            _ = try await store.applyGroupEventPage(.init(roomID: Self.room, events: [event], nextRoomSequence: event.roomSequence, hasMore: false))
        }
        let original = try record(2)
        try await applyRoomEvent(original)
        if location == "history" { try await applyRoomEvent(record(4)) }
        let column = location == "history" ? "membership_revision" : location
        let before = try await store.groupEventCursor(roomID: Self.room)
        // A subsequent room event must validate retained history before
        // reducing the current role; corruption cannot be silently skipped.
        try await store.databasePool.write { db in
            try db.execute(sql: "UPDATE member_effects SET \(column) = ? WHERE source_event_id = ?",
                arguments: [value, original.sourceEventID.rawValue])
        }
        let incoming = try location == "history" ? record(5) : record(3)
        await #expect(throws: ClientProjectionError.invalidMessagePayload) { try await applyRoomEvent(incoming) }
        #expect(try await store.groupEventCursor(roomID: Self.room) == before)
        let state = try await store.databasePool.read { db in
            let type = try String.fetchOne(db, sql: "SELECT typeof(\(column)) FROM member_effects WHERE source_event_id = ?", arguments: [original.sourceEventID.rawValue])
            let raw = try Double.fetchOne(db, sql: "SELECT \(column) FROM member_effects WHERE source_event_id = ?", arguments: [original.sourceEventID.rawValue])
            let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM member_effects")
            let role = try Int64.fetchOne(db, sql: "SELECT membership_revision FROM group_member_roles")
            return (type, raw, count, role)
        }
        #expect(state.0 == "real")
        #expect(state.1 == value)
        #expect(state.2 == (location == "history" ? 2 : 1))
        #expect(state.3 == (location == "history" ? 4 : 2))
        try await store.databasePool.write { db in
            try db.execute(sql: "UPDATE member_effects SET \(column) = ? WHERE source_event_id = ?",
                arguments: [2, original.sourceEventID.rawValue])
        }
        try await applyRoomEvent(incoming)
        #expect(try await store.groupEventCursor(roomID: Self.room) == incoming.roomSequence)
        #expect(try await store.cursor() == nil)
        try await store.close()
    }

    @Test("membership entry checks viewer and room profile storage before applying", arguments:
        ["viewer", "profile"], [1.5, Double(Int64.max)])
    func membershipEntryStorageTypes(location: String, value: Double) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "member-entry-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try GRDBLocalSyncStore(databaseURL: directory.appending(path: "client.sqlite"),
            installationBinding: .init(value: UUID()), userID: Self.viewer)
        func batch(_ sequence: UInt64, user: UserID, revision: Int) throws -> ClientSyncBatch {
            try .init(generation: 1, records: [.init(sequence: sequence, sourceEventID: .init(uuid: UUID()),
                projectionKind: "membership", payload: Self.membership(user: user, action: "add", revision: revision))],
                nextSyncToken: .init("entry"), receipt: .init("entry"), hasMore: false, capabilityProfile: "base")
        }
        _ = try await store.apply(batch(1, user: Self.viewer, revision: 1))
        let before = try await store.cursor()
        let table = location == "viewer" ? "room_membership_states" : "room_profile_projections"
        try await store.databasePool.write { try $0.execute(sql: "UPDATE \(table) SET membership_revision = ?", arguments: [value]) }
        let incoming = try batch(2, user: location == "viewer" ? Self.viewer : Self.member, revision: 2)
        await #expect(throws: ClientProjectionError.invalidMessagePayload) { try await store.apply(incoming) }
        #expect(try await store.cursor() == before)
        let raw = try await store.databasePool.read { db in
            let value = try Double.fetchOne(db, sql: "SELECT membership_revision FROM \(table)")
            let type = try String.fetchOne(db, sql: "SELECT typeof(membership_revision) FROM \(table)")
            let effects = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM member_effects")
            return (value, type, effects)
        }
        #expect(raw.0 == value)
        #expect(raw.1 == "real")
        #expect(raw.2 == 1)
        try await store.databasePool.write { try $0.execute(sql: "UPDATE \(table) SET membership_revision = 1") }
        _ = try await store.apply(incoming)
        #expect(try await store.cursor()?.appliedSequence == 2)
        #expect(try await store.roomProfile(roomID: Self.room)?.membershipRevision == 2)
        try await store.close()
    }

    @Test("snapshot member history validates integer storage before reducing roles", arguments:
        ["live-membership_revision", "live-room_sequence", "live-projection_sequence", "shadow-membership_revision", "shadow-room_sequence", "shadow-projection_sequence"],
        [1.5, Double(Int64.max)])
    func snapshotMemberStorageTypes(location: String, value: Double) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "member-snapshot-storage-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try GRDBLocalSyncStore(databaseURL: directory.appending(path: "client.sqlite"), installationBinding: .init(value: UUID()), userID: Self.viewer)
        let grant = try ClientSyncRecord(sequence: 1, sourceEventID: .init(uuid: UUID()), projectionKind: "membership",
            payload: Self.membership(user: Self.viewer, action: "add", revision: 1))
        let role = try ClientGroupEvent(sourceEventID: .init(uuid: UUID()), roomSequence: 10, projectionKind: "group_capability",
            payload: testRoomEventPayloadData(["event_type": "group.member_role_changed", "room_id": Self.room.rawValue,
                "target_user_id": Self.member.rawValue, "role": "admin", "membership_revision": 2, "room_sequence": 10]))
        _ = try await store.apply(.init(generation: 1, records: [grant], nextSyncToken: .init("members"), receipt: .init("members"), hasMore: false, capabilityProfile: "base"))
        _ = try await store.applyGroupEventPage(.init(roomID: Self.room, events: [role], nextRoomSequence: 10, hasMore: false))
        let removal = try ClientGroupEvent(sourceEventID: .init(uuid: UUID()), roomSequence: 20, projectionKind: "membership",
            payload: Self.membership(user: Self.member, action: "remove", revision: 3, isRoomEvent: true))
        _ = try await store.applyGroupEventPage(.init(roomID: Self.room, events: [removal], nextRoomSequence: 20, hasMore: false))
        let manifest = try await Self.importSnapshot(store, items: [
            .init(key: .init(projectionKind: "room", entityKey: Self.room.rawValue), sourceEventID: grant.sourceEventID, sequence: 1, payload: grant.payload)
        ])
        let shadow = location.hasPrefix("shadow-")
        let table = shadow ? "snapshot_shadow_member_effects" : "member_effects"
        let column = String(location.split(separator: "-", maxSplits: 1)[1])
        let cursor = try await store.cursor()
        let original = try await store.databasePool.write { db in
            if shadow {
                // Shadow history is a local copy of the room log, never a
                // public record supplied by the personal snapshot. Inject its
                // corruption explicitly to exercise the staging validator.
                try db.execute(sql: "INSERT INTO snapshot_shadow_member_effects SELECT * FROM member_effects WHERE source_event_id = ?",
                    arguments: [role.sourceEventID.rawValue])
            }
            let original = try #require(try Int64.fetchOne(db, sql: "SELECT \(column) FROM \(table) WHERE source_event_id = ?", arguments: [role.sourceEventID.rawValue]))
            try db.execute(sql: "UPDATE \(table) SET \(column) = ? WHERE source_event_id = ?", arguments: [value, role.sourceEventID.rawValue])
            return original
        }
        await #expect(throws: ClientProjectionError.invalidMessagePayload) { try await store.prepareSnapshotActivation(manifest) }
        #expect(try await store.cursor() == cursor)
        #expect(try await store.groupEventCursor(roomID: Self.room) == 20)
        let state = try await store.databasePool.read { db in
            let raw = try Double.fetchOne(db, sql: "SELECT \(column) FROM \(table) WHERE source_event_id = ?", arguments: [role.sourceEventID.rawValue])
            let type = try String.fetchOne(db, sql: "SELECT typeof(\(column)) FROM \(table) WHERE source_event_id = ?", arguments: [role.sourceEventID.rawValue])
            let roles = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM group_member_roles")
            let prepared = try Bool.fetchOne(db, sql: "SELECT activation_prepared FROM snapshot_import")
            return (raw, type, roles, prepared)
        }
        #expect(state.0 == value)
        #expect(state.1 == "real")
        #expect(state.2 == 0)
        #expect(state.3 == false)
        try await store.databasePool.write { try $0.execute(sql: "UPDATE \(table) SET \(column) = ? WHERE source_event_id = ?", arguments: [original, role.sourceEventID.rawValue]) }
        try await store.prepareSnapshotActivation(manifest)
        try await store.activateAcknowledgedSnapshot(manifest)
        #expect(try await store.cursor()?.generation == 2)
        #expect(try await store.databasePool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM group_member_roles") } == 0)
        #expect(try await store.groupEventCursor(roomID: Self.room) == 20)
        try await store.close()
    }

    @Test("ownership roles converge across room and personal sync; dissolution survives snapshot recovery", arguments: [true, false])
    func groupLifecycleProjectionRecovery(personalFirst: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "group-lifecycle-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try GRDBLocalSyncStore(databaseURL: directory.appending(path: "client.sqlite"), installationBinding: .init(value: UUID()), userID: Self.viewer)
        let grant = try ClientSyncRecord(sequence: 1, sourceEventID: .init(uuid: UUID()), projectionKind: "membership", payload: Self.membership(user: Self.viewer, action: "add", revision: 1))
        _ = try await store.apply(.init(generation: 1, records: [grant], nextSyncToken: .init("grant"), receipt: .init("grant"), hasMore: false, capabilityProfile: "base"))
        var transfer = IMGroupOwnershipTransferredPayload()
        transfer.roomID = try Self.room.requireWireBytes()
        transfer.ownerUserID = try Self.member.requireWireBytes()
        transfer.previousOwnerUserID = try Self.viewer.requireWireBytes()
        transfer.actorUserID = try Self.viewer.requireWireBytes()
        transfer.membershipRevision = 2
        transfer.roomSequence = 1
        transfer.title = "Recovery"
        transfer.capacityClass = .standard
        transfer.createdAtMs = 1000
        transfer.serverCreatedAtMs = 2000
        var personalTransfer = IMPersonalSyncPayload()
        personalTransfer.ownershipTransferred = transfer
        var roomTransfer = IMRoomEventPayload()
        roomTransfer.ownershipTransferred = transfer
        let source = EventID(uuid: UUID())
        let personal = try ClientSyncRecord(sequence: 2, sourceEventID: source, projectionKind: "membership", payload: personalTransfer.serializedDeterministicData())
        let page = try ClientGroupEventPage(roomID: Self.room, events: [.init(sourceEventID: source, roomSequence: 1, projectionKind: "membership", payload: roomTransfer.serializedDeterministicData())], nextRoomSequence: 1, hasMore: false)
        if personalFirst { _ = try await store.apply(.init(generation: 1, records: [personal], nextSyncToken: .init("transfer"), receipt: .init("transfer"), hasMore: false, capabilityProfile: "base")) }
        _ = try await store.applyGroupEventPage(page)
        if !personalFirst { _ = try await store.apply(.init(generation: 1, records: [personal], nextSyncToken: .init("transfer"), receipt: .init("transfer"), hasMore: false, capabilityProfile: "base")) }
        #expect(try await store.roomProfile(roomID: Self.room)?.ownerUserID == Self.member)
        let roles = try await store.databasePool.read { try String.fetchAll($0, sql: "SELECT role FROM group_member_roles ORDER BY role") }
        #expect(roles == ["member", "owner"])
        let snapshotRecord = personalFirst ? personal : grant
        let manifest = try await Self.importSnapshot(store, items: [.init(key: .init(projectionKind: "room", entityKey: Self.room.rawValue), sourceEventID: snapshotRecord.sourceEventID, sequence: snapshotRecord.sequence, payload: snapshotRecord.payload)])
        try await store.prepareSnapshotActivation(manifest)
        try await store.activateAcknowledgedSnapshot(manifest)
        #expect(try await store.databasePool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM group_member_roles") } == 2)
        #expect(try await store.roomProfile(roomID: Self.room)?.ownerUserID == Self.member)
        var dissolved = IMPersonalSyncPayload()
        dissolved.groupDissolved.roomID = try Self.room.requireWireBytes()
        dissolved.groupDissolved.ownerUserID = try Self.member.requireWireBytes()
        dissolved.groupDissolved.previousOwnerUserID = try Self.member.requireWireBytes()
        dissolved.groupDissolved.actorUserID = try Self.member.requireWireBytes()
        dissolved.groupDissolved.membershipRevision = 3
        dissolved.groupDissolved.roomSequence = 2
        dissolved.groupDissolved.title = "Recovery"
        dissolved.groupDissolved.capacityClass = .standard
        dissolved.groupDissolved.createdAtMs = 1000
        dissolved.groupDissolved.serverCreatedAtMs = 3000
        let dissolution = try ClientSyncRecord(sequence: 11, sourceEventID: .init(uuid: UUID()), projectionKind: "membership", payload: dissolved.serializedDeterministicData())
        _ = try await store.apply(.init(generation: 2, records: [dissolution], nextSyncToken: .init("closed"), receipt: .init("closed"), hasMore: false, capabilityProfile: "base"))
        #expect(try await store.roomProfile(roomID: Self.room) == nil)
        #expect(try await store.databasePool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM group_member_roles") } == 0)
        // A delayed grant must not resurrect a dissolved room.
        let delayed = try ClientSyncRecord(sequence: 12, sourceEventID: grant.sourceEventID, projectionKind: "membership", payload: grant.payload)
        _ = try await store.apply(.init(generation: 2, records: [delayed], nextSyncToken: .init("late"), receipt: .init("late"), hasMore: false, capabilityProfile: "base"))
        #expect(try await store.roomProfile(roomID: Self.room) == nil)
        try await store.close()
    }

    private static func importSnapshot(_ store: GRDBLocalSyncStore, items: [SnapshotProjectionItem]) async throws -> ClientSnapshotManifest {
        let projection = try SnapshotProjectionV3Page(items: items.sorted { $0.key < $1.key })
        let encoded = try SnapshotProjectionV3Codec.encode(projection)
        let initial = SnapshotV3Digest.initial(baseSequence: 10, capabilityProfile: "base")
        let digest = SnapshotV3Digest.page(encoded)
        let manifest = try ClientSnapshotManifest(reset: .init(snapshotID: .init(uuid: UUID()),
            generation: 2, baseSequence: 10, expiresAt: .distantFuture),
            rootDigest: SnapshotV3Digest.next(previous: initial, pageIndex: 0, pageDigest: digest,
                firstKey: projection.firstKey, lastKey: projection.lastKey, itemCount: UInt32(items.count)),
            pageCount: 1, totalItems: UInt64(items.count), totalBytes: UInt64(encoded.count),
            nextSyncToken: .init("snapshot"), receipt: .init("snapshot"), capabilityProfile: "base")
        try await store.beginReset(manifest.reset)
        try await store.beginSnapshotImport(manifest, initialDigest: initial)
        try await store.applySnapshotPage(.init(index: 0, digest: digest,
            firstKey: projection.firstKey, lastKey: projection.lastKey, itemCount: items.count, payload: encoded), for: manifest)
        return manifest
    }

    private static func membership(user: UserID, action: String, revision: Int, isRoomEvent: Bool = false) throws -> Data {
        var m = IMGroupMembershipChangedPayload()
        m.roomID = try room.requireWireBytes()
        m.targetUserID = try user.requireWireBytes()
        m.action = action == "add" ? .add : (action == "remove" ? .remove : .UNRECOGNIZED(999))
        m.membershipRevision = UInt64(revision)
        m.title = "Recovery"
        m.ownerUserID = try viewer.requireWireBytes()
        m.capacityClass = .standard
        m.createdAtMs = 1000
        m.serverCreatedAtMs = Int64(revision * 1000)
        if isRoomEvent {
            var wire = IMRoomEventPayload()
            wire.membershipChanged = m
            return try wire.serializedDeterministicData()
        } else {
            var wire = IMPersonalSyncPayload()
            wire.membershipChanged = m
            return try wire.serializedDeterministicData()
        }
    }
}
