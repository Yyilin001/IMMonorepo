import IMServerContracts
import Foundation
import IMCore

public struct UserRoomDirectoryService: Sendable {
    private let snapshotSource: any RoomRecoveryDirectoryReading
    private let cursorCodec: UserRoomDirectoryCursorCodec

    public init(snapshotSource: any RoomRecoveryDirectoryReading, cursorCodec: UserRoomDirectoryCursorCodec) {
        self.snapshotSource = snapshotSource
        self.cursorCodec = cursorCodec
    }

    public func list(actorUserID: UserID, cursor: String?, pageSize: Int) async throws -> UserRoomDirectoryPage {
        guard actorUserID.uuidValue != nil, pageSize > 0, pageSize <= 100 else {
            throw RoomRecoveryReadError.invalidRequest
        }
        let position = try cursor.map { try cursorCodec.decode($0, userID: actorUserID) }
        let after = position?.after
        let snapshot = try await snapshotSource.snapshot(actorUserID: actorUserID, after: after,
            limit: pageSize)
        if let position, position.topologyGeneration != snapshot.generation { throw RoomRecoveryReadError.topologyChanged }
        let slice = snapshot.slice
        guard slice.entries.count <= pageSize,
              Set(slice.entries.map(\.roomID)).count == slice.entries.count,
              !slice.hasMore || slice.scannedThrough != nil,
              slice.scannedThrough == nil || slice.scannedThrough != after else {
            throw RoomRecoveryReadError.corruptPersistence
        }
        let next: String?
        if slice.hasMore {
            next = try cursorCodec.encode(userID: actorUserID, topologyGeneration: snapshot.generation,
                after: slice.scannedThrough)
        } else { next = nil }
        return .init(rooms: slice.entries, nextCursor: next, topologyGeneration: snapshot.generation)
    }
}
