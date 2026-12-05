import Foundation
import IMCore
import SwiftUI
import IMClientKit

@MainActor
@Observable
final class RootNavigationStore {
    enum Tab: Hashable {
        case conversations
        case contacts
        case account
    }

    enum ConversationAction { case newDirect, newGroup, search, favorites, preferences }
    var conversationAction: ConversationAction?
    var path = NavigationPath()
    var fixtureRoomID: String?
    var selectedTab: Tab = .conversations

    /// In-context navigation keeps the originating tab and every back-stack entry.
    /// Cross-tab shortcuts continue to use showConversation(_:).
    func pushConversation(_ target: ConversationDestination) {
        switch target {
        case .room(let route):
            guard (try? RoomID(route.roomID)) != nil else { return }
            path.append(route)
        case .localDirect(let route): path.append(route)
        }
    }

    func showConversation(_ target: ConversationDestination) {
        switch target {
        case .room(let route): showConversation(roomID: route.roomID, messageID: route.messageID)
        case .localDirect(let route):
            var destination = NavigationPath()
            destination.append(route)
            selectedTab = .conversations
            path = destination
        }
    }

    func showConversation(roomID: String, messageID: String? = nil) {
        guard (try? RoomID(roomID)) != nil else { return }
        // Commit the cross-tab destination here, even when the tab's root view
        // is offscreen. Popping a profile must not race an onChange consumer.
        var destination = NavigationPath()
        destination.append(ConversationRoute(roomID: roomID, messageID: messageID))
        selectedTab = .conversations
        path = destination
    }
}
