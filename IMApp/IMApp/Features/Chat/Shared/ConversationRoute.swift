import Foundation
import IMCore

/// A destination in the authenticated app's shared navigation stack.
struct ConversationRoute: Hashable {
    let roomID: RoomID
    var messageID: MessageID? = nil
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
