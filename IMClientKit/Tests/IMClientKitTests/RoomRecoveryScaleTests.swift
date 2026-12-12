import Foundation
import GRDB
import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Testing

/// Explicit scale gate: production recovery and SQLite, deterministic network boundary.
@Suite("Room recovery SQLite scale", .timeLimit(.minutes(10)))
struct RoomRecoveryScaleTests {
    @Test("1000-room reconnect reuses completed discovery and pulls only changed rooms")
    func thousandRoomReconnect() async throws {
        try await durableNonemptyRooms(count: 1000)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["IM_CLIENT_RECOVERY_SCALE"] == "1"), arguments: [1_000, 10_000])
    func durableNonemptyRooms(count: Int) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "room-scale-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "client.sqlite")
        let binding = LocalInstallationBinding(value: UUID())
        let user = UserID(uuid: UUID())
        let store = try GRDBLocalSyncStore(databaseURL: url, installationBinding: binding, userID: user)
        try await store.databasePool.write {
            try $0.execute(sql: "INSERT INTO sync_cursor(singleton,state,generation,applied_sequence,server_acknowledged_sequence,sync_token) VALUES(1,'ready',1,0,0,'initial')")
        }
        let wire = ScaleRecoveryWire(count: count)
        let engine = RoomRecoveryEngine(transport: wire, latestVisible: wire, store: store,
            groupEvents: GroupEventSyncEngine(transport: wire, store: store))
        let start = ContinuousClock.now
        var rounds = 0
        while rounds < count {
            _ = try await engine.runBudget(userID: user, maximumDirectoryPages: 1, maximumRooms: 100)
            rounds += 1
            let progress = try await engine.progress()
            if progress.directoryComplete && progress.pendingRoomCount == 0 { break }
        }
        #expect(rounds < count)
        let progress = try await engine.progress()
        #expect(progress.directoryComplete && progress.pendingRoomCount == 0)
        await engine.stop()
        try await verify(store, count: count)
        try await store.databasePool.close()
        let reopened = try GRDBLocalSyncStore(databaseURL: url, installationBinding: binding, userID: user)
        try await verify(reopened, count: count)
        let reconnect = RoomRecoveryEngine(transport: wire, latestVisible: wire, store: reopened,
            groupEvents: GroupEventSyncEngine(transport: wire, store: reopened))
        let oldStateReads = await wire.stateReads
        let reconnectStart = ContinuousClock.now
        let unchanged = try await reconnect.runBudget(userID: user, maximumDirectoryPages: 1, maximumRooms: 100)
        let reconnectDuration = reconnectStart.duration(to: .now)
        #expect(unchanged.directoryComplete && unchanged.directoryPages == 0 && unchanged.processedRooms == 0)
        #expect(await wire.directoryPages == count / 100)
        #expect(await wire.contentPulls == count)
        #expect(await wire.stateReads == oldStateReads)
        // Changes committed while this device was offline are delivered by the
        // account cursor, not by a recreated per-room listener or directory scan.
        let changed = Array(wire.rooms.prefix(3))
        for room in changed { await wire.advance(room) }
        let records = try changed.enumerated().map { index, room in
            var headPayload = IMPersonalSyncPayload()
            headPayload.roomHead.roomID = try room.requireWireBytes()
            headPayload.roomHead.roomSequence = 2
            headPayload.roomHead.membershipRevision = 1
            return try ClientSyncRecord(sequence: UInt64(index + 1), sourceEventID: .init(uuid: UUID()), projectionKind: "room_head",
                payload: headPayload.serializedDeterministicData())
        }
        _ = try await reopened.apply(.init(generation: 1, records: records, nextSyncToken: .init("changed"),
            receipt: .init("changed-receipt"), hasMore: false, capabilityProfile: "base"))
        for _ in 0..<10 {
            _ = try await reconnect.runBudget(userID: user, maximumDirectoryPages: 1, maximumRooms: 100)
            if try await reconnect.progress().pendingRoomCount == 0 { break }
        }
        #expect(try await reconnect.progress().pendingRoomCount == 0)
        #expect(await wire.directoryPages == count / 100)
        #expect(await wire.contentPulls == count + 3)
        #expect(try await reopened.databasePool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM message_projections WHERE text_body = 'incremental-message'") } == 3)
        for room in changed { #expect(try await reopened.groupEventCursor(roomID: room) == 2) }
        await reconnect.stop()
        try await reopened.databasePool.close()
        print("IM_CLIENT_RECOVERY_SCALE rooms=\(count) rounds=\(rounds) elapsed=\(start.duration(to: .now)) reconnect=\(reconnectDuration) reconnect_directory_pages=0 reconnect_state_reads=0 incremental_rooms=3")
    }

    private func verify(_ store: GRDBLocalSyncStore, count: Int) async throws {
        let counts = try await store.databasePool.read { db in
            try [
                Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message_projections WHERE text_body = 'scale-message'"),
                Int.fetchOne(db, sql: "SELECT COUNT(*) FROM group_event_cursors WHERE applied_room_sequence = 1 AND history_incomplete = 0"),
                Int.fetchOne(db, sql: "SELECT COUNT(*) FROM room_sync_states"),
                Int.fetchOne(db, sql: "SELECT COUNT(*) FROM room_recovery_work")
            ]
        }
        #expect(counts == [count, count, count, 0])
    }
}

private actor ScaleRecoveryWire: ClientRoomRecoveryTransport, ClientGroupEventTransport, ClientRoomLatestVisibleTransport {
    let rooms: [RoomID]
    let sender = UserID(uuid: UUID())
    private(set) var directoryPages = 0
    private(set) var contentPulls = 0
    private(set) var stateReads = 0
    private var secondMessages: [RoomID: MessageID] = [:]
    func advance(_ room: RoomID) { secondMessages[room] = .init(uuid: UUID()) }
    private func head(_ room: RoomID) -> UInt64 { secondMessages[room] == nil ? 1 : 2 }
    private func message(_ room: RoomID, _ sequence: UInt64) -> MessageID {
        sequence == 1 ? .init(uuid: room.uuidValue!) : secondMessages[room]!
    }
    init(count: Int) { rooms = (0..<count).map { _ in RoomID(uuid: UUID()) } }
    func startAccountRoomChanges() -> UUID { UUID() }
    func userRoomDirectory(cursor: String?, pageSize: Int) throws -> ClientUserRoomPage {
        #expect(pageSize <= 100)
        let offset = cursor.flatMap(Int.init) ?? 0
        let end = min(rooms.count, offset + pageSize)
        directoryPages += 1
        return try .init(rooms: rooms[offset..<end].map {
            try .init(roomID: $0, kind: .group, viewerMembershipRevision: 1, ownerEpoch: 1)
        }, nextCursor: end < rooms.count ? String(end) : nil, topologyGeneration: "scale")
    }
    func roomSyncStates(roomIDs: [RoomID]) throws -> [RoomID: ClientRoomStateResult] {
        #expect(roomIDs.count <= 100)
        stateReads += roomIDs.count
        return try Dictionary(uniqueKeysWithValues: roomIDs.map {
            ($0, .state(try .init(roomID: $0, ownerEpoch: 1, viewerMembershipRevision: 1,
                head: head($0), trimmedThrough: 0, readThrough: 0, latestOwnMessageSequence: 0, unreadCount: 0)))
        })
    }
    func latestVisible(roomIDs: [RoomID]) throws -> [RoomID: ClientRoomLatestVisibleResult] {
        #expect(roomIDs.count <= 100)
        return try Dictionary(uniqueKeysWithValues: roomIDs.map {
            ($0, .snapshot(try .init(roomID: $0, ownerEpoch: 1, membershipRevision: 1, head: head($0),
                latest: .init(id: message($0, head($0)), senderID: sender, sequence: head($0), revision: 1,
                    preview: "scale-message", mediaCount: 0, createdAt: Date(timeIntervalSince1970: 1_750_000_000)))))
        })
    }
    func pullGroupEvents(roomID: RoomID, afterRoomSequence: UInt64, pageSize: Int) throws -> ClientGroupEventPage {
        contentPulls += 1
        let target = head(roomID)
        let events = try (afterRoomSequence < target ? Array((afterRoomSequence + 1)...target) : []).map { sequence in
            let id = message(roomID, sequence)
            var payload = IMRoomEventPayload()
            payload.messageAccepted.roomID = try roomID.requireWireBytes()
            payload.messageAccepted.roomSequence = sequence
            payload.messageAccepted.messageID = try id.requireWireBytes()
            payload.messageAccepted.messageRevision = 1
            payload.messageAccepted.senderUserID = try sender.requireWireBytes()
            payload.messageAccepted.text = sequence == 1 ? "scale-message" : "incremental-message"
            payload.messageAccepted.serverCreatedAtMs = 1_750_000_000_000
            return try ClientGroupEvent(sourceEventID: .init(id.rawValue),
                roomSequence: sequence, projectionKind: "message", payload: payload.serializedDeterministicData())
        }
        return try .init(roomID: roomID, events: events, nextRoomSequence: target, hasMore: false)
    }
}
