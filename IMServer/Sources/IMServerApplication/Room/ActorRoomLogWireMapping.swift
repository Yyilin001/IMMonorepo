import IMServerContracts
import IMActorContracts

public extension ActorRoomLogFailureWire {
    init(_ error: GroupEventLogError) {
        switch error {
        case .invalidRequest: self = .invalidRequest
        case .roomNotFound: self = .roomNotFound
        case .actorNotMember: self = .actorNotMember
        case .corruptPersistenceState: self = .corruptPersistenceState
        }
    }

    func domainError() -> GroupEventLogError {
        switch self {
        case .invalidRequest: .invalidRequest
        case .roomNotFound: .roomNotFound
        case .actorNotMember: .actorNotMember
        case .corruptPersistenceState: .corruptPersistenceState
        }
    }
}

public extension ActorRoomLogEntryWire {
    init(_ value: GroupEventLogEntry) throws {
        try self.init(
            sourceEventID: value.sourceEventID, roomSequence: value.roomSequence,
            projectionKind: value.projectionKind, payload: value.payload
        )
    }

    func domainValue() throws -> GroupEventLogEntry {
        try GroupEventLogEntry(
            sourceEventID: sourceEventID, roomSequence: roomSequence,
            projectionKind: projectionKind, payload: payload
        )
    }
}

public extension ActorRoomLogPageWire {
    init(_ value: GroupEventLogPage) throws {
        try self.init(
            roomID: value.roomID, events: value.events.map(ActorRoomLogEntryWire.init),
            nextRoomSequence: value.nextRoomSequence, hasMore: value.hasMore,
            logTrimmedThroughRoomSequence: value.logTrimmedThroughRoomSequence
        )
    }

    func domainValue() throws -> GroupEventLogPage {
        try GroupEventLogPage(
            roomID: roomID, events: events.map { try $0.domainValue() },
            nextRoomSequence: nextRoomSequence, hasMore: hasMore,
            logTrimmedThroughRoomSequence: logTrimmedThroughRoomSequence
        )
    }
}

public extension ActorRoomLogSubscriptionWire {
    init(_ value: GroupEventSubscription) throws {
        try self.init(
            roomID: value.roomID, highWatermark: value.highWatermark,
            membershipRevision: value.membershipRevision
        )
    }

    func domainValue() throws -> GroupEventSubscription {
        try GroupEventSubscription(
            roomID: roomID, highWatermark: highWatermark, membershipRevision: membershipRevision
        )
    }
}
