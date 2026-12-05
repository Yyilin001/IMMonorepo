import Foundation
/// A destination in the authenticated app's shared navigation stack.
struct ConversationRoute: Hashable {
    let roomID: String
    var messageID: String? = nil
}

/// Local conversation identity remains distinct from a server room identifier.
struct LocalDirectConversationRoute: Hashable {
    let operationID: UUID
}

enum ConversationDestination: Hashable {
    case room(ConversationRoute)
    case localDirect(LocalDirectConversationRoute)

    init(roomID: String, messageID: String? = nil) {
        self = .room(.init(roomID: roomID, messageID: messageID))
    }
}
