import IMServerContracts
import Foundation
import IMActorContracts
import IMCore

private func verifyRoomItems(_ actual: [RoomID], expected: [RoomID]?) throws {
    guard actual.count <= ActorRoomRecoveryBatchQueryWire.maximumRoomCount,
          Set(actual).count == actual.count else { throw ActorRoomRecoveryWireError.invalidResult }
    if let expected {
        guard actual.count == expected.count, Set(actual) == Set(expected) else {
            throw ActorRoomRecoveryWireError.invalidResult
        }
    }
}

public extension ActorRoomSynchronizationStateWire {
    init(_ value: RoomSynchronizationState) {
        self.init(roomID: value.roomID, ownerEpoch: value.ownerEpoch,
                  viewerMembershipRevision: value.viewerMembershipRevision, head: value.head,
                  trimmedThrough: value.trimmedThrough, readThrough: value.readThrough,
                  latestOwnMessageSequence: value.latestOwnMessageSequence, unreadCount: value.unreadCount)
    }
    func domainValue() throws -> RoomSynchronizationState {
        try .init(roomID: roomID, ownerEpoch: ownerEpoch,
                  viewerMembershipRevision: viewerMembershipRevision, head: head,
                  trimmedThrough: trimmedThrough, readThrough: readThrough,
                  latestOwnMessageSequence: latestOwnMessageSequence, unreadCount: unreadCount)
    }
}

public extension ActorRoomStateReadWire {
    init(_ value: RoomStateReadResult) {
        switch value {
        case .state(let state): self = .state(.init(state))
        case .unavailable: self = .unavailable
        case .retry: self = .retry
        }
    }
    func domainValue() throws -> RoomStateReadResult {
        switch self {
        case .state(let state): return .state(try state.domainValue())
        case .unavailable: return .unavailable
        case .retry: return .retry
        }
    }
}

public extension ActorRoomStateBatchWire {
    init(_ values: [RoomID: RoomStateReadResult], requestedRoomIDs: [RoomID]) throws {
        try verifyRoomItems(Array(values.keys), expected: requestedRoomIDs)
        self.init(items: try requestedRoomIDs.map { id in
            guard let result = values[id] else { throw ActorRoomRecoveryWireError.invalidResult }
            return .init(roomID: id, result: .init(result))
        })
    }
    func domainValue(expectedRoomIDs: [RoomID]? = nil) throws -> [RoomID: RoomStateReadResult] {
        try verifyRoomItems(items.map(\.roomID), expected: expectedRoomIDs)
        var values: [RoomID: RoomStateReadResult] = [:]
        for item in items {
            let result = try item.result.domainValue()
            if case .state(let state) = result, state.roomID != item.roomID {
                throw ActorRoomRecoveryWireError.invalidResult
            }
            values[item.roomID] = result
        }
        return values
    }
}

public extension ActorRoomLatestMessageWire {
    init(_ value: RoomLatestVisible.Message) {
        self.init(id: value.id, senderID: value.senderID, sequence: value.sequence,
                  revision: value.revision, preview: value.preview, mediaCount: value.mediaCount,
                  createdAt: value.createdAt)
    }
    func domainValue() throws -> RoomLatestVisible.Message {
        try .init(id: id, senderID: senderID, sequence: sequence, revision: revision,
                  preview: preview, mediaCount: mediaCount, createdAt: createdAt)
    }
}

public extension ActorRoomLatestVisibleWire {
    init(_ value: RoomLatestVisible) {
        self.init(roomID: value.roomID, ownerEpoch: value.ownerEpoch,
                  membershipRevision: value.membershipRevision, head: value.head,
                  latest: value.latest.map(ActorRoomLatestMessageWire.init))
    }
    func domainValue() throws -> RoomLatestVisible {
        try .init(roomID: roomID, ownerEpoch: ownerEpoch,
                  membershipRevision: membershipRevision, head: head,
                  latest: try latest?.domainValue())
    }
}

public extension ActorRoomLatestVisibleReadWire {
    init(_ value: RoomLatestVisibleResult) {
        switch value {
        case .snapshot(let snapshot): self = .snapshot(.init(snapshot))
        case .unavailable: self = .unavailable
        case .retry: self = .retry
        }
    }
    func domainValue() throws -> RoomLatestVisibleResult {
        switch self {
        case .snapshot(let snapshot): return .snapshot(try snapshot.domainValue())
        case .unavailable: return .unavailable
        case .retry: return .retry
        }
    }
}

public extension ActorRoomLatestVisibleBatchWire {
    init(_ values: [RoomID: RoomLatestVisibleResult], requestedRoomIDs: [RoomID]) throws {
        try verifyRoomItems(Array(values.keys), expected: requestedRoomIDs)
        self.init(items: try requestedRoomIDs.map { id in
            guard let result = values[id] else { throw ActorRoomRecoveryWireError.invalidResult }
            return .init(roomID: id, result: .init(result))
        })
    }
    func domainValue(expectedRoomIDs: [RoomID]? = nil) throws -> [RoomID: RoomLatestVisibleResult] {
        try verifyRoomItems(items.map(\.roomID), expected: expectedRoomIDs)
        var values: [RoomID: RoomLatestVisibleResult] = [:]
        for item in items {
            let result = try item.result.domainValue()
            if case .snapshot(let snapshot) = result, snapshot.roomID != item.roomID {
                throw ActorRoomRecoveryWireError.invalidResult
            }
            values[item.roomID] = result
        }
        return values
    }
}

public extension ActorRoomRecoveryReadErrorWire {
    init(_ value: RoomRecoveryReadError) {
        switch value {
        case .invalidRequest: self = .invalidRequest
        case .corruptPersistence: self = .corruptPersistence
        case .invalidCursor: self = .invalidCursor
        case .topologyChanged: self = .topologyChanged
        }
    }
    func domainValue() -> RoomRecoveryReadError {
        switch self {
        case .invalidRequest: .invalidRequest
        case .corruptPersistence: .corruptPersistence
        case .invalidCursor: .invalidCursor
        case .topologyChanged: .topologyChanged
        }
    }
}
