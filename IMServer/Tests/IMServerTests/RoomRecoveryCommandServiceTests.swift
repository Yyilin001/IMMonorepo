@testable import IMServerApplication
@testable import IMServerContracts
import Foundation
import IMCore
@testable import IMServerInfrastructure
import Testing
@testable import IMServerGateway

@Suite("Room recovery command boundary")
struct RoomRecoveryCommandServiceTests {
    @Test("state, unavailable and retry remain distinct on the wire")
    func explicitResults() async throws {
        let ids = (0..<3).map { _ in RoomID(uuid: UUID()) }
        let state = try RoomSynchronizationState(roomID: ids[0], ownerEpoch: 1,
            viewerMembershipRevision: 1, head: 10, trimmedThrough: 0,
            readThrough: 3, latestOwnMessageSequence: 5, unreadCount: 3)
        let reader = CommandStateFixture(values: [ids[0]: .state(state), ids[1]: .unavailable, ids[2]: .retry])
        var request = IMRoomSyncStateBatch()
        request.roomIds = try ids.map { try $0.requireWireBytes() }
        let response = try await makeService(reader).batch(request, actorUserID: .init(uuid: UUID()))
        let rooms = response.roomSyncStateBatchResult.rooms
        #expect(rooms.map(\.roomID) == (try ids.map { try $0.requireWireBytes() }))
        #expect(rooms[0].state.unreadCount == 3)
        #expect(rooms[0].state.head == 10)
        #expect(rooms[1].result == .unavailable(.init()))
        guard case .retry? = rooms[2].result else {
            Issue.record("Expected an explicit retry result")
            return
        }
        #expect(rooms[2].retry.retryAfterSeconds > 0)
    }

    @Test("invalid batches never reach persistence", arguments: [0, 101, 2])
    func invalidRequest(count: Int) async throws {
        let reader = CommandStateFixture(values: [:])
        var request = IMRoomSyncStateBatch()
        request.roomIds = Array(repeating: UUID().wireBytes, count: count)
        let service = try makeService(reader)
        await #expect(throws: RoomRecoveryReadError.invalidRequest) {
            try await service.batch(request, actorUserID: .init(uuid: UUID()))
        }
        #expect(await reader.calls == 0)
    }

    @Test("missing state results fail instead of reporting a complete batch")
    func incompleteBatch() async throws {
        let service = try makeService(CommandStateFixture(values: [:]))
        var request = IMRoomSyncStateBatch()
        request.roomIds = [UUID().wireBytes]
        await #expect(throws: RoomRecoveryReadError.corruptPersistence) {
            try await service.batch(request, actorUserID: .init(uuid: UUID()))
        }
    }

    private func makeService(_ reader: CommandStateFixture) throws -> RoomRecoveryCommandService {
        let source = CommandTopologyFixture()
        let directory = UserRoomDirectoryService(snapshotSource: source,
            cursorCodec: try .init(key: Data(repeating: 1, count: 32)))
        return try .init(directory: directory, states: reader, latestVisible: .init(reader: reader))
    }
}

private actor CommandStateFixture: RoomStateReading, RoomLatestVisibleReading {
    func latestVisible(roomIDs: [RoomID], actorUserID: UserID) async throws -> [RoomID: RoomLatestVisibleResult] {
        throw RoomRecoveryReadError.invalidRequest
    }
    let values: [RoomID: RoomStateReadResult]
    private(set) var calls = 0
    init(values: [RoomID: RoomStateReadResult]) { self.values = values }
    func states(roomIDs: [RoomID], actorUserID: UserID) async throws -> [RoomID: RoomStateReadResult] {
        calls += 1
        return values
    }
}

private struct CommandTopologyFixture: RoomRecoveryDirectoryReading {
    func snapshot(actorUserID: UserID, after: RoomID?, limit: Int) async throws -> RoomRecoveryDirectorySnapshot {
        try .init(generation: "1", slice: .init(entries: [], scannedThrough: nil, hasMore: false))
    }
}
