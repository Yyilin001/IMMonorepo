import IMActorContracts
import IMCore

/// A committed ordinary message can still advance its authorized subscription
/// stream when the bounded mailbox has no space for another live body.
public struct CommittedRoomMessageHeader: Equatable, Sendable {
    public let roomID: RoomID
    public let roomSequence: UInt64
    public let sourceEventID: EventID
    public let membershipRevision: UInt64

    public init?(_ message: AcceptedMessage) {
        guard let sourceEventID = message.sourceEventID, let revision = message.acceptedMembershipRevision,
              revision <= UInt64(Int64.max), message.media.isEmpty, message.mediaPresentations.isEmpty,
              message.mentions.isEmpty, message.entities.isEmpty, message.replyTo == nil else { return nil }
        roomID = message.roomID
        roomSequence = message.roomSequence
        self.sourceEventID = sourceEventID
        membershipRevision = revision
    }
}

public enum CommittedRoomMessageFact: Equatable, Sendable {
    case body(AcceptedMessage)
    case header(CommittedRoomMessageHeader)

    public var roomID: RoomID {
        switch self {
        case .body(let message): message.roomID
        case .header(let header): header.roomID
        }
    }

    public var roomSequence: UInt64 {
        switch self {
        case .body(let message): message.roomSequence
        case .header(let header): header.roomSequence
        }
    }
}

public struct RoomCommittedFactsBatch: Equatable, Sendable {
    public let activation: RoomActivationToken
    public let facts: [CommittedRoomMessageFact]
    public let dirtyHighWatermark: UInt64?

    public init(activation: RoomActivationToken, facts: [CommittedRoomMessageFact], dirtyHighWatermark: UInt64?) {
        self.activation = activation
        self.facts = facts
        self.dirtyHighWatermark = dirtyHighWatermark
    }
}
