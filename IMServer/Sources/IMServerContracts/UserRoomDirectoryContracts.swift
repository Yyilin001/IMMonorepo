import Foundation
import IMCore

public struct UserRoomDirectoryPage: Sendable {
    public let rooms: [UserRoomDirectoryEntry]
    public let nextCursor: String?
    public let topologyGeneration: String

    package init(rooms: [UserRoomDirectoryEntry], nextCursor: String?, topologyGeneration: String) {
        self.rooms = rooms
        self.nextCursor = nextCursor
        self.topologyGeneration = topologyGeneration
    }
}

/// One authoritative page, including its topology generation.
public struct RoomRecoveryDirectorySnapshot: Sendable {
    public let generation: String
    public let slice: UserRoomDirectorySlice
    public init(generation: String, slice: UserRoomDirectorySlice) throws {
        guard !generation.isEmpty, generation.utf8.count <= 128 else { throw RoomRecoveryReadError.invalidRequest }
        self.generation = generation; self.slice = slice
    }
}
public protocol RoomRecoveryDirectoryReading: Sendable {
    func snapshot(actorUserID: UserID, after: RoomID?, limit: Int) async throws -> RoomRecoveryDirectorySnapshot
}
