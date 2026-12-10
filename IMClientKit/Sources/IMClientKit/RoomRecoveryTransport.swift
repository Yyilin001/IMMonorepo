import Foundation
import IMCore

public struct ClientUserRoomEntry: Equatable, Sendable {
    public let roomID: RoomID
    public let kind: ClientRoomKind
    public let viewerMembershipRevision: UInt64
    public let ownerEpoch: UInt64

    public init(roomID: RoomID, kind: ClientRoomKind, viewerMembershipRevision: UInt64, ownerEpoch: UInt64) throws {
        guard roomID.uuidValue != nil,
              viewerMembershipRevision <= UInt64(Int64.max), ownerEpoch <= UInt64(Int64.max)
        else { throw RealtimeTransportError.unexpectedResponse }
        self.roomID = roomID
        self.kind = kind
        self.viewerMembershipRevision = viewerMembershipRevision
        self.ownerEpoch = ownerEpoch
    }
}

public struct ClientUserRoomPage: Equatable, Sendable {
    public let rooms: [ClientUserRoomEntry]
    public let nextCursor: String?
    public let topologyGeneration: String

    public init(rooms: [ClientUserRoomEntry], nextCursor: String?, topologyGeneration: String) throws {
        guard rooms.count <= 100, Set(rooms.map(\.roomID)).count == rooms.count,
              !topologyGeneration.isEmpty, topologyGeneration.utf8.count <= 128,
              nextCursor.map({ !$0.isEmpty && $0.utf8.count <= 2048 }) ?? true
        else { throw RealtimeTransportError.unexpectedResponse }
        self.rooms = rooms
        self.nextCursor = nextCursor
        self.topologyGeneration = topologyGeneration
    }
}

public enum ClientRoomStateResult: Equatable, Sendable {
    case state(RoomSynchronizationState)
    case unavailable
    case retry(afterSeconds: UInt32)
}

public protocol ClientRoomRecoveryTransport: Sendable {
    func startAccountRoomChanges() async throws -> UUID
    func userRoomDirectory(cursor: String?, pageSize: Int) async throws -> ClientUserRoomPage
    func roomSyncStates(roomIDs: [RoomID]) async throws -> [RoomID: ClientRoomStateResult]
}

public enum ClientRoomRecoveryError: Error, Equatable, Sendable {
    /// Persist a fresh scan with an empty cursor; retrying the old token cannot recover.
    case directoryResetRequired
}

extension ProtobufSyncTransport: ClientRoomRecoveryTransport {
    public func startAccountRoomChanges() async throws -> UUID {
        var request = IMEnvelope()
        request.accountRoomChangesStart = .init()
        let response = try await requestEnvelope(request)
        guard case .accountRoomChangesReady(let ready)? = response.body else {
            try throwServerErrorIfPresent(response)
            throw RealtimeTransportError.unexpectedResponse
        }
        guard let epoch = try? UUID(wireBytes: ready.connectionEpoch) else { throw RealtimeTransportError.unexpectedResponse }
        return epoch
    }

    public func userRoomDirectory(cursor: String?, pageSize: Int) async throws -> ClientUserRoomPage {
        guard pageSize > 0, pageSize <= 100,
              cursor.map({ !$0.isEmpty && $0.utf8.count <= 2048 }) ?? true
        else { throw RealtimeTransportError.unexpectedResponse }
        var request = IMEnvelope()
        request.userRoomDirectoryList.pageSize = UInt32(pageSize)
        request.userRoomDirectoryList.cursor = cursor ?? ""
        let response = try await requestEnvelope(request)
        if case .error(let error)? = response.body, error.code == "ROOM_DIRECTORY_RESET_REQUIRED" {
            throw ClientRoomRecoveryError.directoryResetRequired
        }
        guard case .userRoomDirectoryPage(let page)? = response.body else {
            try throwServerErrorIfPresent(response)
            throw RealtimeTransportError.unexpectedResponse
        }
        guard page.rooms.count <= pageSize, page.nextCursor.isEmpty || page.nextCursor != cursor else {
            throw RealtimeTransportError.unexpectedResponse
        }
        let rooms = try page.rooms.map { room -> ClientUserRoomEntry in
            let kind: ClientRoomKind
            switch room.roomKind {
            case .direct: kind = .direct
            case .group: kind = .group
            case .unspecified, .UNRECOGNIZED: throw RealtimeTransportError.unexpectedResponse
            }
            guard let roomID = try? RoomID(wireBytes: room.roomID) else { throw RealtimeTransportError.unexpectedResponse }
            return try ClientUserRoomEntry(roomID: roomID, kind: kind,
                viewerMembershipRevision: room.viewerMembershipRevision, ownerEpoch: room.ownerEpoch)
        }
        return try .init(rooms: rooms, nextCursor: page.nextCursor.isEmpty ? nil : page.nextCursor,
                         topologyGeneration: page.topologyGeneration)
    }

    public func roomSyncStates(roomIDs: [RoomID]) async throws -> [RoomID: ClientRoomStateResult] {
        guard !roomIDs.isEmpty, roomIDs.count <= 100, roomIDs.allSatisfy({ $0.uuidValue != nil }) else {
            throw RealtimeTransportError.unexpectedResponse
        }
        let ids = Set(roomIDs)
        var request = IMEnvelope()
        request.roomSyncStateBatch.roomIds = ids.sorted { $0.rawValue < $1.rawValue }.compactMap(\.wireBytes)
        let response = try await requestEnvelope(request)
        guard case .roomSyncStateBatchResult(let batch)? = response.body else {
            try throwServerErrorIfPresent(response)
            throw RealtimeTransportError.unexpectedResponse
        }
        guard batch.rooms.count == ids.count else { throw RealtimeTransportError.unexpectedResponse }
        var result: [RoomID: ClientRoomStateResult] = [:]
        for item in batch.rooms {
            guard let id = try? RoomID(wireBytes: item.roomID) else { throw RealtimeTransportError.unexpectedResponse }
            guard ids.contains(id), result[id] == nil else { throw RealtimeTransportError.unexpectedResponse }
            switch item.result {
            case .state(let state):
                guard (try? RoomID(wireBytes: state.roomID)) == id else { throw RealtimeTransportError.unexpectedResponse }
                let value = try RoomSynchronizationState(roomID: id, ownerEpoch: state.ownerEpoch,
                    viewerMembershipRevision: state.viewerMembershipRevision, head: state.head,
                    trimmedThrough: state.trimmedThrough, readThrough: state.readThrough,
                    latestOwnMessageSequence: state.latestOwnMessageSequence)
                guard value.unreadCount == state.unreadCount else { throw RealtimeTransportError.unexpectedResponse }
                result[id] = .state(value)
            case .unavailable: result[id] = .unavailable
            case .retry(let retry): result[id] = .retry(afterSeconds: retry.retryAfterSeconds)
            case nil: throw RealtimeTransportError.unexpectedResponse
            }
        }
        return result
    }
}
