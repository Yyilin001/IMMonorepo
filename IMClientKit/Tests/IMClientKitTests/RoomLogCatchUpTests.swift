import Foundation
import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Testing

@Suite("Finite room-log catch-up", .timeLimit(.minutes(1)))
struct RoomLogCatchUpTests {
    @Test("a sparse online batch applies only its continuous prefix and later closes the gap")
    func sparsePrefix() async throws {
        let room = try makeRooms(1)[0], store = CatchUpStore(rooms: [])
        let transport = CatchUpTransport(tails: [room: 3])
        let engine = GroupEventSyncEngine(transport: transport, store: store)
        let events = try (1...3).map { try makeCatchUpRoomEvent(room: room, sequence: UInt64($0)) }
        let sparse = GroupEventAvailabilityHint(roomID: room, highWatermark: 3, liveEvents: [events[0], events[2]])
        #expect(try await !engine.applyOnlineEvents(sparse))
        #expect(await store.groupEventCursor(roomID: room) == 1)
        #expect(try await engine.applyOnlineEvents(sparse.coalescing(with: .init(roomID: room,
            highWatermark: 2, liveEvents: [events[1]]))))
        #expect(await store.groupEventCursor(roomID: room) == 3)
        #expect(await transport.roomsRequested().isEmpty)
    }

    @Test("online bodies persist in unopened rooms and gaps never skip the durable cursor")
    func onlineBodiesAndGaps() async throws {
        let room = try makeRooms(1)[0], store = CatchUpStore(rooms: [])
        let transport = CatchUpTransport(tails: [room: 3])
        let engine = GroupEventSyncEngine(transport: transport, store: store)
        let first = try makeCatchUpRoomEvent(room: room, sequence: 1)
        let third = try makeCatchUpRoomEvent(room: room, sequence: 3)
        let firstApplied = try await engine.applyOnlineEvents(.init(roomID: room, highWatermark: 1, liveEvents: [first]))
        #expect(firstApplied)
        #expect(await store.groupEventCursor(roomID: room) == 1)
        let gapApplied = try await engine.applyOnlineEvents(.init(roomID: room, highWatermark: 3, liveEvents: [third]))
        #expect(!gapApplied)
        #expect(await store.groupEventCursor(roomID: room) == 1)
        #expect(await transport.roomsRequested().isEmpty)
        try await engine.synchronizeUntilCaughtUp(roomID: room)
        #expect(await store.groupEventCursor(roomID: room) == 3)
        let replayApplied = try await engine.applyOnlineEvents(.init(roomID: room, highWatermark: 1, liveEvents: [first]))
        #expect(replayApplied)
        #expect(await store.groupEventCursor(roomID: room) == 3)
    }

    @Test("online application yields recovery work without waiting for or cancelling an in-flight pull")
    func onlineAndPullShareRoomFlight() async throws {
        let rooms = try makeRooms(2), room = rooms[0], otherRoom = rooms[1]
        let store = CatchUpStore(rooms: rooms)
        let transport = GatedCatchUpTransport(room: room)
        let engine = GroupEventSyncEngine(transport: transport, store: store)
        let pull = Task { try await engine.synchronizeOnePage(roomID: room) }
        await transport.started.wait()
        let event = try makeCatchUpRoomEvent(room: room, sequence: 2)
        let applied = try await engine.applyOnlineEvents(.init(roomID: room, highWatermark: 2, liveEvents: [event]))
        #expect(!applied)
        #expect(await store.groupEventCursor(roomID: room) == 0)
        let otherEvent = try makeCatchUpRoomEvent(room: otherRoom, sequence: 1)
        let otherApplied = try await engine.applyOnlineEvents(.init(roomID: otherRoom,
            highWatermark: 1, liveEvents: [otherEvent]))
        #expect(otherApplied)
        #expect(await store.groupEventCursor(roomID: otherRoom) == 1)
        // Completion above must happen while the original network request is held.
        await transport.release.signal()
        _ = try await pull.value
        #expect(await store.groupEventCursor(roomID: room) == 1)
        _ = try await engine.synchronizeOnePage(roomID: room)
        #expect(await transport.cursors() == [0, 1])
        #expect(await store.groupEventCursor(roomID: room) == 2)
    }

    @Test("a server claiming more without cursor progress is rejected")
    func rejectsNoProgressLoop() async throws {
        let room = try makeRooms(1)[0]
        let engine = GroupEventSyncEngine(
            transport: NoProgressCatchUpTransport(), store: CatchUpStore(rooms: [room])
        )
        await #expect(throws: RealtimeTransportError.unexpectedResponse) {
            _ = try await engine.synchronizeOnePage(roomID: room)
        }
    }

    @Test("foreground and maintenance pulls serialize the complete room cursor operation")
    func concurrentPagesUseCommittedCursor() async throws {
        let room = try makeRooms(1)[0]
        let store = CatchUpStore(rooms: [room])
        let transport = GatedCatchUpTransport(room: room)
        let engine = GroupEventSyncEngine(transport: transport, store: store)
        let foreground = Task { try await engine.synchronizeOnePage(roomID: room) }
        await transport.started.wait()
        let maintenance = Task { try await engine.synchronizeOnePage(roomID: room) }
        await transport.release.signal()
        _ = try await foreground.value
        _ = try await maintenance.value
        #expect(await transport.cursors() == [0, 1])
        #expect(await store.groupEventCursor(roomID: room) == 2)
    }

    @Test("cancelling a pull rejects a transport that returns late and leaves it resumable")
    func cancelledPageDoesNotApplyLateResponse() async throws {
        let room = try makeRooms(1)[0]
        let store = CatchUpStore(rooms: [room])
        let transport = GatedCatchUpTransport(room: room)
        let engine = GroupEventSyncEngine(transport: transport, store: store)
        let work = Task { try await engine.synchronizeOnePage(roomID: room) }
        await transport.started.wait()
        work.cancel()
        await transport.release.signal()
        await #expect(throws: CancellationError.self) { _ = try await work.value }
        #expect(await store.groupEventCursor(roomID: room) == 0)
        _ = try await engine.synchronizeOnePage(roomID: room)
        #expect(await transport.cursors() == [0, 0])
        #expect(await store.groupEventCursor(roomID: room) == 1)
    }

    private func makeRooms(_ count: Int) throws -> [RoomID] {
        try (1...count).map { try .init(String(format: "00000000-0000-0000-0000-%012x", $0)) }
    }
}

private actor CatchUpStore: LocalGroupEventStore {
    private var rooms: [RoomID]
    private var sequences: [RoomID: UInt64] = [:]
    private var fenced = false
    let fenceHit = CatchUpSignal()
    init(rooms: [RoomID]) { self.rooms = rooms }
    func add(_ room: RoomID) { rooms.append(room) }
    func setFenced(_ value: Bool) { fenced = value }
    func knownRoomLogRoomIDs(after roomID: RoomID?, limit: Int) -> [RoomID] {
        Array(rooms.sorted { $0.rawValue < $1.rawValue }
            .filter { candidate in roomID.map { candidate.rawValue > $0.rawValue } ?? true }.prefix(limit))
    }
    func isKnownRoomLogRoom(roomID: RoomID) -> Bool { rooms.contains(roomID) }
    func markRoomEventUnauthorized(roomID: RoomID) { rooms.removeAll { $0 == roomID } }
    func groupEventCursor(roomID: RoomID) -> UInt64 { sequences[roomID, default: 0] }
    func applyGroupEventPage(_ page: ClientGroupEventPage) async throws -> UInt64 {
        if fenced {
            await fenceHit.signal()
            throw ClientSyncError.resetPending
        }
        sequences[page.roomID] = page.nextRoomSequence
        return page.nextRoomSequence
    }
    func applyGroupEventPageReportingChanges(_ page: ClientGroupEventPage) async throws -> GroupEventPageCommit {
        let inserted = page.events.filter { $0.roomSequence > sequences[page.roomID, default: 0] }.count
        return try .init(appliedThrough: try await applyGroupEventPage(page), insertedEventCount: inserted)
    }
}

private actor CatchUpTransport: ClientGroupEventTransport {
    private let tails: [RoomID: UInt64]
    private var requests: [RoomID] = []
    init(tails: [RoomID: UInt64]) { self.tails = tails }
    func pullGroupEvents(roomID: RoomID, afterRoomSequence: UInt64, pageSize: Int) throws -> ClientGroupEventPage {
        requests.append(roomID)
        let tail = tails[roomID, default: 0]
        let next = min(tail, afterRoomSequence + UInt64(pageSize))
        let events = try (afterRoomSequence..<next).map { value in
            try makeCatchUpRoomEvent(room: roomID, sequence: value + 1)
        }
        return try .init(roomID: roomID, events: events, nextRoomSequence: next, hasMore: next < tail)
    }
    func roomsRequested() -> [RoomID] { requests }
}

private struct NoProgressCatchUpTransport: ClientGroupEventTransport {
    func pullGroupEvents(roomID: RoomID, afterRoomSequence: UInt64, pageSize: Int) throws -> ClientGroupEventPage {
        try .init(roomID: roomID, events: [], nextRoomSequence: afterRoomSequence, hasMore: true)
    }
}

private actor CatchUpSignal {
    private var signalled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if signalled { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func signal() {
        signalled = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

private actor GatedCatchUpTransport: ClientGroupEventTransport {
    let started = CatchUpSignal()
    let release = CatchUpSignal()
    private let room: RoomID
    private var requestedCursors: [UInt64] = []
    init(room: RoomID) { self.room = room }
    func pullGroupEvents(roomID: RoomID, afterRoomSequence: UInt64, pageSize: Int) async throws -> ClientGroupEventPage {
        requestedCursors.append(afterRoomSequence)
        if requestedCursors.count == 1 {
            await started.signal()
            await release.wait() // Deliberately ignores cancellation.
        }
        return try .init(roomID: room, events: [], nextRoomSequence: afterRoomSequence + 1, hasMore: false)
    }
    func cursors() -> [UInt64] { requestedCursors }
}

private func makeCatchUpRoomEvent(room: RoomID, sequence: UInt64) throws -> ClientGroupEvent {
    try ClientGroupEvent(
        sourceEventID: .init(UUID().uuidString),
        roomSequence: sequence,
        projectionKind: "message",
        payload: testRoomEventPayloadData([
            "event_type": "message.accepted",
            "room_id": room.rawValue,
            "room_sequence": sequence,
            "message_id": UUID().uuidString,
            "message_revision": 1,
            "sender_user_id": "00000000-0000-4000-8000-000000000001",
            "text": "catch-up-\(sequence)",
            "server_created_at_ms": 1_750_000_000_000
        ])
    )
}
