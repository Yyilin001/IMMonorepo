import Foundation
import IMCore

/// A destination in the authenticated app's shared navigation stack.
struct ConversationRoute: Hashable {
    let roomID: RoomID
    var messageID: MessageID? = nil
}

/// Secondary search results list scoped to a single conversation.
struct ConversationMessageSearchRoute: Hashable {
    let roomID: RoomID
    let initialQuery: String
}

/// Secondary routes pushed from an open conversation detail view.
enum ConversationDetailDestination: Hashable {
    case settings(roomID: String)
    case chatSearch(roomID: String)
    case profile(ProfileViewLookupKey)
}

/// Local conversation identity remains distinct from a server room identifier.
struct LocalDirectConversationRoute: Hashable {
    let operationID: DirectRoomOperationID
}

enum ConversationDestination: Hashable {
    case room(ConversationRoute)
    case localDirect(LocalDirectConversationRoute)

    init(roomID: RoomID, messageID: MessageID? = nil) {
        self = .room(.init(roomID: roomID, messageID: messageID))
    }
}
