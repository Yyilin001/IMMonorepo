@testable import IMServerContracts
import Foundation
import IMCore
@testable import IMServerInfrastructure
import SwiftProtobuf
import Testing
@testable import IMServerGateway

@Suite("Latest visible response budget")
struct RoomLatestVisibleCommandServiceTests {
    @Test func boundedResponseKeepsEveryRequestedIdentity() async throws {
        let ids = (0..<100).map { _ in RoomID(uuid: UUID()) }
        let values = try Dictionary(uniqueKeysWithValues: ids.map { id in
            (id, RoomLatestVisibleResult.snapshot(try .init(roomID: id, ownerEpoch: 1, membershipRevision: 1,
                head: 2, latest: .init(id: .init(uuid: UUID()), senderID: .init(uuid: UUID()), sequence: 1,
                    revision: 1, preview: String(repeating: "😀", count: 128), mediaCount: 0, createdAt: .now))))
        })
        let service = try RoomLatestVisibleCommandService(reader: LatestCommandFixture(values: values), maximumResponseBytes: 8192)
        var request = IMRoomLatestVisibleBatch(); request.roomIds = try ids.map { try $0.requireWireBytes() }
        let response = try await service.batch(request, actorUserID: .init(uuid: UUID()))
        #expect(try response.serializedData().count <= 8192)
        let rooms = response.roomLatestVisibleBatchResult.rooms
        #expect(rooms.map(\.roomID) == (try ids.map { try $0.requireWireBytes() }))
        #expect(rooms.contains { if case .snapshot? = $0.result { true } else { false } })
        #expect(rooms.contains { if case .retry? = $0.result { true } else { false } })
    }

    @Test func incompleteResultsFailBeforeEncoding() async throws {
        let service = try RoomLatestVisibleCommandService(reader: LatestCommandFixture(values: [:]))
        var request = IMRoomLatestVisibleBatch(); request.roomIds = [UUID().wireBytes]
        let captured = request
        await #expect(throws: RoomRecoveryReadError.corruptPersistence) {
            try await service.batch(captured, actorUserID: .init(uuid: UUID()))
        }
    }
}

private struct LatestCommandFixture: RoomLatestVisibleReading {
    let values: [RoomID: RoomLatestVisibleResult]
    func latestVisible(roomIDs: [RoomID], actorUserID: UserID) async throws -> [RoomID: RoomLatestVisibleResult] { values }
}
