import Foundation
import IMCore

/// The immutable delivery inputs captured by the transaction that mutated the room.
package struct RoomDispatchFact: Sendable, Equatable {
    package let eventID: UUID
    package let messageID: UUID?
    package let roomID: RoomID
    package let roomSequence: UInt64
    package let membershipRevision: UInt64
    package let senderID: UserID?
    package let directRecipientID: UserID?
    package let groupCapacityClass: GroupCapacityClass?
    package let mentionedUserIDs: Set<UserID>
    package let mentionsEveryone: Bool
    package let createdAtTimestamp: PersistenceTimestamp
    package var position: RoomDispatchPosition { .init(sequence: roomSequence, eventID: eventID) }
    package var canCoalesce: Bool {
        messageID != nil && groupCapacityClass == .large && mentionedUserIDs.isEmpty && !mentionsEveryone
    }
    package var isPureReadDiffusion: Bool {
        groupCapacityClass == .large && (messageID == nil || (mentionedUserIDs.isEmpty && !mentionsEveryone))
    }

    package func requiresSyncLog(for userID: UserID) -> Bool {
        groupCapacityClass != .large || (messageID != nil && mentionedUserIDs.contains(userID))
    }

    package func requiresNotification(for userID: UserID) -> Bool {
        messageID != nil && userID != senderID
            && (groupCapacityClass != .large || mentionsEveryone || mentionedUserIDs.contains(userID))
    }

    package func withGroupCapacityClass(_ capacityClass: GroupCapacityClass?) -> RoomDispatchFact {
        RoomDispatchFact(
            eventID: eventID,
            messageID: messageID,
            roomID: roomID,
            roomSequence: roomSequence,
            membershipRevision: membershipRevision,
            senderID: senderID,
            directRecipientID: directRecipientID,
            groupCapacityClass: capacityClass,
            mentionedUserIDs: mentionedUserIDs,
            mentionsEveryone: mentionsEveryone,
            createdAtTimestamp: createdAtTimestamp
        )
    }

    package init(eventID: UUID, messageID: UUID?, roomID: RoomID, roomSequence: UInt64,
                 membershipRevision: UInt64, senderID: UserID?, directRecipientID: UserID?,
                 groupCapacityClass: GroupCapacityClass? = nil,
                 mentionedUserIDs: Set<UserID>, mentionsEveryone: Bool,
                 createdAtTimestamp: PersistenceTimestamp) {
        self.eventID = eventID
        self.messageID = messageID
        self.roomID = roomID
        self.roomSequence = roomSequence
        self.membershipRevision = membershipRevision
        self.senderID = senderID
        self.directRecipientID = directRecipientID
        self.groupCapacityClass = groupCapacityClass
        self.mentionedUserIDs = mentionedUserIDs
        self.mentionsEveryone = mentionsEveryone
        self.createdAtTimestamp = createdAtTimestamp
    }
}

/// Distinct room-change facts can share a sequence. Use the immutable event ID
/// as the tie-breaker in CDC batches, durable cursors and recovery scans.
package struct RoomDispatchPosition: Sendable, Comparable {
    package static let initial = Self(sequence: 0, eventID: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)))
    package let sequence: UInt64
    package let eventID: UUID

    package init(sequence: UInt64, eventID: UUID) {
        self.sequence = sequence
        self.eventID = eventID
    }

    package static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.sequence != rhs.sequence { return lhs.sequence < rhs.sequence }
        // PostgreSQL compares UUID bytes in this order, including cursor ties.
        return withUnsafeBytes(of: lhs.eventID.uuid) { left in
            withUnsafeBytes(of: rhs.eventID.uuid) { right in left.lexicographicallyPrecedes(right) }
        }
    }
}

package struct RoomDispatchFactTarget: Sendable {
    package let userID: UserID
    package let facts: [RoomDispatchFact]

    package init(userID: UserID, facts: [RoomDispatchFact]) {
        self.userID = userID
        self.facts = facts
    }
}

package enum RoomDispatchError: Error, Sendable {
    case invalidInput, corruptPersistence
}
