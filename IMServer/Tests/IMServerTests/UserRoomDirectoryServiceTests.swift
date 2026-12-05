import Foundation
import IMCore
@testable import IMServerApplication
@testable import IMServerContracts
import Testing

struct UserRoomDirectoryServiceTests {
    @Test func emptyFilteredPageContinuesAtLastScannedRoom() async throws {
        let source = DirectoryProbe(), user = UserID(uuid: UUID())
        let service = try UserRoomDirectoryService(snapshotSource: source, cursorCodec: .init(key: Data(repeating: 7, count: 32)))
        let page = try await service.list(actorUserID: user, cursor: nil, pageSize: 1)
        let cursor = try #require(page.nextCursor)
        #expect(page.rooms.isEmpty)
        let last = try await service.list(actorUserID: user, cursor: cursor, pageSize: 1)
        #expect(last.rooms.isEmpty && last.nextCursor == nil)
        #expect(await source.scanned == [nil, source.room])
    }
}

private actor DirectoryProbe: RoomRecoveryDirectoryReading {
    let room = RoomID(uuid: UUID())
    private(set) var scanned: [RoomID?] = []
    func snapshot(actorUserID: UserID, after: RoomID?, limit: Int) throws -> RoomRecoveryDirectorySnapshot {
        scanned.append(after)
        return try .init(generation: "one", slice: .init(entries: [], scannedThrough: after == nil ? room : nil, hasMore: after == nil))
    }
}
