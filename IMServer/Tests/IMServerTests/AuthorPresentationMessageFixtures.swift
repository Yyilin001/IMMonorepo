import Foundation
import IMCore
import IMRealtimeProtocol
@testable import IMServerContracts

enum AuthorPresentationMessageFixtures {
    /// Uses the production full-replacement contract. The editing actor is
    /// deliberately different so a hint cannot substitute it for the sender.
    static func edited(room: RoomID, author: UserID) throws -> Data {
        let sourceID = UUID(), source = EventID(uuid: sourceID)
        let draft = AcceptedMessageDraft(messageID: .init(uuid: UUID()), roomID: room, roomSequence: 1,
            senderUserID: author, clientMessageID: .init(uuid: UUID()), text: "original", entities: [],
            createdAt: Date(timeIntervalSince1970: 1))
        let message = draft.materialized(mediaPresentations: [], sourceEventID: source,
            acceptedMembershipRevision: 1, directRecipientUserID: .init(uuid: UUID()),
            projectionCreatedAtUnixMilliseconds: 1_000)
        let state = try MessageProjectionState(accepted: message, forwardedFromMessageID: nil,
            forwardedFromUserID: nil).applyingEdit(revision: 2, text: "edited", entities: [])
        let replacement = try MessageEditReplacement(state: state,
            acceptance: .init(eventID: sourceID, membershipRevision: 1, roomSequence: 1))
        return try TestWirePayloads.roomEditedData(
            roomID: try requireUuid(room),
            roomSequence: 2,
            messageID: try requireUuid(draft.messageID),
            messageRevision: 2,
            text: "edited",
            actorUserID: UUID(),
            replacement: try replacement.toWirePayload()
        )
    }

    private static func requireUuid<Tag>(_ id: Identifier<Tag>) throws -> UUID {
        guard let uuid = id.uuidValue else {
            throw MessageProjectionStateError.invalidPayload
        }
        return uuid
    }
}
