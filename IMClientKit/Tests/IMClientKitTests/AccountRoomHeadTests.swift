import Foundation
import GRDB
import IMCore
import IMRealtimeProtocol
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Testing

@Suite("Durable account room heads")
struct AccountRoomHeadTests {
    @Test("receiving messages advances room recovery and the timeline without invalidating avatars", .timeLimit(.minutes(1)))
    func incomingMessagesPreservePresentationGrants() async throws {
        try await withStore { store, user in
            let room = RoomID(uuid: UUID()), sender = UserID(uuid: UUID())
            let scope = try await store.beginRoomRecoveryScan(userID: user)
            var updates = await store.projectionChanges().makeAsyncIterator()
            _ = await updates.next()
            for sequence: UInt64 in 1...2 {
                _ = try await store.apply(batch([record(sequence, room, sequence, 1)]))
                let work = try #require(try await store.roomRecoveryWork(
                    scope: scope, limit: 1, oldestFirst: true, now: .now).first)
                #expect(work.targetHead == sequence)
                _ = try await store.commitRoomRecoveryState(.init(roomID: room, ownerEpoch: 1,
                    viewerMembershipRevision: 1, head: sequence, trimmedThrough: 0, readThrough: 0,
                    latestOwnMessageSequence: 0, unreadCount: 0), work: work, now: .now)
                let payload = try testRoomEventPayloadData([
                    "event_type": "message.accepted", "room_id": room.rawValue, "room_sequence": sequence,
                    "message_id": MessageID(uuid: UUID()).rawValue, "message_revision": 1,
                    "sender_user_id": sender.rawValue, "text": "hello", "server_created_at_ms": 1_750_000_000_000
                ])
                _ = try await store.applyGroupEventPage(.init(roomID: room, events: [
                    .init(sourceEventID: .init(uuid: UUID()), roomSequence: sequence,
                          projectionKind: "message", payload: payload)
                ], nextRoomSequence: sequence, hasMore: false))
                let change = try #require(await updates.next())
                #expect(change.scopes.contains(.conversations))
                #expect(change.scopes.contains(.conversationTimeline))
                #expect(!change.scopes.contains(.presentations))
                #expect(change.presentations == .none)
            }
        }
    }

    @Test("personal cursor and recovery responsibility roll back together; stale heads do not rewind work")
    func incrementalAtomicityAndOrdering() async throws {
        try await withStore { store, user in
            let room = RoomID(uuid: UUID())
            let scope = try await store.beginRoomRecoveryScan(userID: user)
            let newer = try record(1, room, 9, 2)
            let invalid = try ClientSyncRecord(sequence: 2, sourceEventID: .init(uuid: UUID()),
                projectionKind: "room_head", payload: testPersonalSyncPayloadData(projectionKind: "room_head", [
                    "room_id": "invalid", "room_sequence": 0, "membership_revision": 0
                ]))
            await #expect(throws: (any Error).self) { _ = try await store.apply(batch([newer, invalid])) }
            #expect(try await store.cursor() == nil)
            #expect(try await store.roomRecoveryWork(scope: scope, limit: 5, oldestFirst: true, now: .now).isEmpty)
            _ = try await store.apply(batch([newer]))
            let first = try #require(try await store.roomRecoveryWork(scope: scope, limit: 5, oldestFirst: true, now: .now).first)
            #expect(first.targetHead == 9 && first.requiresState)
            #expect(try await store.groupEventAccess(roomID: room) == nil)
            #expect(try await store.groupEventCursor(roomID: room) == 0)
            _ = try await store.apply(batch([record(2, room, 5, 1)]))
            #expect(try await store.roomRecoveryWork(scope: scope, limit: 5, oldestFirst: true, now: .now).first?.requestRevision == first.requestRevision)
            #expect(try await store.cursor()?.appliedSequence == 2)
            await #expect(throws: ClientProjectionError.invalidMessagePayload) {
                _ = try await store.apply(batch([record(3, room, 9, 3)]))
            }
            #expect(try await store.cursor()?.appliedSequence == 2)
            var revokeWire = IMPersonalSyncPayload()
            revokeWire.membershipChanged.roomID = try room.requireWireBytes()
            revokeWire.membershipChanged.membershipRevision = 3
            revokeWire.membershipChanged.targetUserID = try user.requireWireBytes()
            revokeWire.membershipChanged.action = .remove
            revokeWire.membershipChanged.title = "Removed"
            revokeWire.membershipChanged.ownerUserID = try user.requireWireBytes()
            revokeWire.membershipChanged.capacityClass = .standard
            revokeWire.membershipChanged.createdAtMs = 1000
            revokeWire.membershipChanged.serverCreatedAtMs = 2000
            let revoke = try ClientSyncRecord(sequence: 3, sourceEventID: .init(uuid: UUID()), projectionKind: "membership",
                payload: revokeWire.serializedDeterministicData())
            _ = try await store.apply(batch([revoke, record(4, room, 10, 2)]))
            #expect(try await store.roomRecoveryWork(scope: scope, limit: 5, oldestFirst: true, now: .now).isEmpty)
            #expect(try await store.databasePool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM account_room_heads") } == 0)
            #expect(try await store.cursor()?.appliedSequence == 4)
        }
    }

    @Test("snapshot heads stay in shadows until activation and request bounded reconciliation")
    func snapshotVisibility() async throws {
        try await withStore { store, user in
            let room = RoomID(uuid: UUID()), scope = try await store.beginRoomRecoveryScan(userID: user)
            try await store.commitRoomRecoveryDirectoryPage(.init(rooms: [], nextCursor: nil, topologyGeneration: "one"),
                expectedCursor: nil, request: try await store.roomRecoveryScan(scope: scope), now: .now)
            let reset = try ClientResetRequired(snapshotID: .init(uuid: UUID()), generation: 2, baseSequence: 10, expiresAt: .distantFuture)
            let item = try SnapshotProjectionItem(key: .init(projectionKind: "room_head", entityKey: room.rawValue),
                sourceEventID: .init(uuid: UUID()), sequence: 10,
                payload: testPersonalSyncPayloadData(projectionKind: "room_head", [
                    "room_id": room.rawValue, "room_sequence": 40, "membership_revision": 2
                ]))
            let fixture = try makeSnapshotFixture(reset: reset, pages: [.init(items: [item])])
            try await store.beginReset(reset)
            try await store.beginSnapshotImport(fixture.manifest, initialDigest: SnapshotV3Digest.initial(baseSequence: 10, capabilityProfile: "base"))
            try await store.applySnapshotPage(fixture.pages[0], for: fixture.manifest)
            #expect(try await store.databasePool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM account_room_heads") } == 0)
            #expect(try await store.roomRecoveryWork(scope: scope, limit: 5, oldestFirst: true, now: .now).isEmpty)
            try await store.prepareSnapshotActivation(fixture.manifest)
            try await store.activateAcknowledgedSnapshot(fixture.manifest)
            #expect(try await store.cursor()?.generation == 2)
            #expect(try await !store.roomRecoveryScan(scope: scope).directoryComplete)
            #expect(try await store.databasePool.read { try Int.fetchOne($0, sql: "SELECT room_sequence FROM account_room_heads") } == 40)
            #expect(try await store.groupEventAccess(roomID: room) == nil)
        }
    }

    @Test("stored non-integer heads cannot advance a durable account cursor", arguments: ["room_sequence", "membership_revision"])
    func corruptHeadStorage(column: String) async throws {
        try await withStore { store, _ in
            let room = RoomID(uuid: UUID())
            _ = try await store.apply(batch([record(1, room, 9, 2)]))
            try await store.databasePool.write { db in
                try db.execute(sql: "UPDATE account_room_heads SET \(column) = 1.5")
            }
            await #expect(throws: ClientSyncError.storageRangeExceeded) {
                _ = try await store.apply(batch([record(2, room, 10, 3)]))
            }
            #expect(try await store.cursor()?.appliedSequence == 1)
        }
    }

    private func record(_ sequence: UInt64, _ room: RoomID, _ head: UInt64, _ revision: UInt64) throws -> ClientSyncRecord {
        try .init(sequence: sequence, sourceEventID: .init(uuid: UUID()), projectionKind: "room_head",
            payload: testPersonalSyncPayloadData(projectionKind: "room_head", [
                "room_id": room.rawValue, "room_sequence": head, "membership_revision": revision
            ]))
    }
    private func batch(_ records: [ClientSyncRecord]) throws -> ClientSyncBatch {
        try .init(generation: 1, records: records, nextSyncToken: .init("next"), receipt: .init("receipt"), hasMore: false, capabilityProfile: "base")
    }
    private func withStore(_ body: (GRDBLocalSyncStore, UserID) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "account-head-test-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let user = UserID(uuid: UUID())
        let store = try GRDBLocalSyncStore(databaseURL: directory.appending(path: "client.sqlite"),
            installationBinding: .init(value: UUID()), userID: user)
        do { try await body(store, user); try await store.close() }
        catch { try? await store.close(); throw error }
    }
}

extension AccountRoomHeadTests {
    @Test("obsolete local account layouts fail at open without altering retained data", arguments: [false, true])
    func rejectsObsoleteSchema(altered: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "account-head-schema-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "client.sqlite"), user = UserID(uuid: UUID())
        let binding = LocalInstallationBinding(value: UUID())
        let store = try GRDBLocalSyncStore(databaseURL: url, installationBinding: binding, userID: user)
        try await store.databasePool.write {
            try $0.execute(sql: altered ? "ALTER TABLE account_room_heads ADD COLUMN incompatible INTEGER" : "DROP TABLE account_room_heads")
            try $0.execute(sql: "CREATE TABLE retained_pending_command(value TEXT); INSERT INTO retained_pending_command VALUES('pending')")
        }
        try await store.close()
        #expect(throws: ClientLocalStorageError.unsupportedAccountRecoverySchema) {
            _ = try GRDBLocalSyncStore(databaseURL: url, installationBinding: binding, userID: user)
        }
        #expect(throws: ClientLocalStorageError.unsupportedAccountRecoverySchema) {
            _ = try GRDBLocalSyncStore(localReadOnlyDatabaseURL: url, installationBinding: binding, userID: user)
        }
        let inspection = try DatabaseQueue(path: url.path)
        defer { try? inspection.close() }
        #expect(try await inspection.read { try String.fetchOne($0, sql: "SELECT value FROM retained_pending_command") } == "pending")
    }
}
