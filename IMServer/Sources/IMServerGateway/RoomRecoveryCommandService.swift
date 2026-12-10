import IMServerApplication
import IMServerContracts
import Foundation
import IMCore

/// 恢复读取的线路边界。认证和准入由网关负责；
/// 这里只接受网关已认证的用户身份。
public protocol RoomRecoveryCommandHandling: Sendable {
    func list(_ request: IMUserRoomDirectoryList, actorUserID: UserID) async throws -> IMEnvelope
    func batch(_ request: IMRoomLatestVisibleBatch, actorUserID: UserID) async throws -> IMEnvelope
    func batch(_ request: IMRoomSyncStateBatch, actorUserID: UserID) async throws -> IMEnvelope
}

public struct RoomRecoveryCommandService: RoomRecoveryCommandHandling {
    private let directory: UserRoomDirectoryService
    private let states: any RoomStateReading
    private let latestVisible: RoomLatestVisibleCommandService

    public init(directory: UserRoomDirectoryService, states: any RoomStateReading, latestVisible: RoomLatestVisibleCommandService) {
        self.directory = directory
        self.states = states
        self.latestVisible = latestVisible
    }

    public func batch(_ request: IMRoomLatestVisibleBatch, actorUserID: UserID) async throws -> IMEnvelope {
        try await latestVisible.batch(request, actorUserID: actorUserID)
    }

    public func list(_ request: IMUserRoomDirectoryList, actorUserID: UserID) async throws -> IMEnvelope {
        let page = try await directory.list(actorUserID: actorUserID,
            cursor: request.cursor.isEmpty ? nil : request.cursor, pageSize: Int(request.pageSize))
        var response = IMEnvelope()
        response.userRoomDirectoryPage = .init()
        response.userRoomDirectoryPage.topologyGeneration = page.topologyGeneration
        response.userRoomDirectoryPage.nextCursor = page.nextCursor ?? ""
        response.userRoomDirectoryPage.rooms = try page.rooms.map { entry in
            guard let roomBytes = entry.roomID.wireBytes else {
                throw RoomRecoveryReadError.corruptPersistence
            }
            var wire = IMUserRoomDirectoryEntry()
            wire.roomID = roomBytes
            switch entry.roomKind {
            case .direct: wire.roomKind = .direct
            case .group: wire.roomKind = .group
            }
            wire.viewerMembershipRevision = entry.viewerMembershipRevision
            wire.ownerEpoch = entry.ownerEpoch
            return wire
        }
        return response
    }

    public func batch(_ request: IMRoomSyncStateBatch, actorUserID: UserID) async throws -> IMEnvelope {
        guard actorUserID.uuidValue != nil, !request.roomIds.isEmpty, request.roomIds.count <= 100 else {
            throw RoomRecoveryReadError.invalidRequest
        }
        let ids = try request.roomIds.map { value -> RoomID in
            guard let uuid = try? UUID(wireBytes: value) else { throw RoomRecoveryReadError.invalidRequest }
            return RoomID(uuid: uuid)
        }
        guard Set(ids).count == ids.count else { throw RoomRecoveryReadError.invalidRequest }
        let results = try await states.states(roomIDs: ids, actorUserID: actorUserID)
        guard Set(results.keys) == Set(ids) else { throw RoomRecoveryReadError.corruptPersistence }
        try Task.checkCancellation()
        var response = IMEnvelope()
        response.roomSyncStateBatchResult = .init()
        response.roomSyncStateBatchResult.rooms = try ids.map { id in
            guard let roomBytes = id.wireBytes else { throw RoomRecoveryReadError.invalidRequest }
            var result = IMRoomSyncStateResult()
            result.roomID = roomBytes
            switch results[id]! {
            case .state(let state):
                guard state.roomID == id else { throw RoomRecoveryReadError.corruptPersistence }
                var wire = IMRoomSyncState()
                wire.roomID = roomBytes
                wire.ownerEpoch = state.ownerEpoch
                wire.viewerMembershipRevision = state.viewerMembershipRevision
                wire.head = state.head
                wire.trimmedThrough = state.trimmedThrough
                wire.readThrough = state.readThrough
                wire.latestOwnMessageSequence = state.latestOwnMessageSequence
                wire.unreadCount = state.unreadCount
                result.state = wire
            case .unavailable:
                result.unavailable = .init()
            case .retry:
                result.retry = .init()
                result.retry.retryAfterSeconds = 1
            }
            return result
        }
        return response
    }
}
