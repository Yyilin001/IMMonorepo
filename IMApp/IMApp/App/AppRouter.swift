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

    enum ConversationAction { case newDirect, newGroup, search, favorites }

    private(set) var conversationAction: ConversationAction?
    private(set) var path = NavigationPath()
    private(set) var selectedTab: Tab = .conversations
    private(set) var fixtureRoomID: String?

    /// NavigationStack needs a writable path; business code uses the intents below.
    var pathBinding: Binding<NavigationPath> {
        Binding(get: { self.path }, set: { self.path = $0 })
    }

    var tabBinding: Binding<Tab> {
        Binding(get: { self.selectedTab }, set: { self.selectedTab = $0 })
    }

    func select(_ tab: Tab) {
        selectedTab = tab
    }

    func request(_ action: ConversationAction) {
        conversationAction = action
    }

    @discardableResult
    func consumeConversationAction() -> ConversationAction? {
        defer { conversationAction = nil }
        return conversationAction
    }

    func popLast() {
        guard path.count > 0 else { return }
        path.removeLast()
    }

    func pop(_ count: Int) {
        let clamped = min(max(0, count), path.count)
        guard clamped > 0 else { return }
        path.removeLast(clamped)
    }

    func reset() {
        path = NavigationPath()
        conversationAction = nil
    }

    func setFixtureRoom(_ roomID: String?) {
        fixtureRoomID = roomID
    }

    func push<Route: Hashable>(_ route: Route) {
        path.append(route)
    }

    /// In-context navigation keeps the originating tab and every back-stack entry.
    /// Cross-tab shortcuts continue to use showConversation(_:).
    func pushConversation(_ target: ConversationDestination) {
        switch target {
        case .room(let route): path.append(route)
        case .localDirect(let route): path.append(route)
        }
    }

    func showConversation(_ target: ConversationDestination) {
        switch target {
        case .room(let route):
            var destination = NavigationPath()
            destination.append(route)
            selectedTab = .conversations
            path = destination
        case .localDirect(let route):
            var destination = NavigationPath()
            destination.append(route)
            selectedTab = .conversations
            path = destination
        }
    }

    func showConversation(roomID: RoomID, messageID: MessageID? = nil) {
        showConversation(ConversationRoute(roomID: roomID, messageID: messageID))
    }

    func showConversation(_ route: ConversationRoute) {
        var destination = NavigationPath()
        destination.append(route)
        selectedTab = .conversations
        path = destination
    }

    func showConversation(roomID: String, messageID: String? = nil) {
        guard let room = try? RoomID(roomID) else { return }
        let message = messageID.flatMap { try? MessageID($0) }
        showConversation(ConversationRoute(roomID: room, messageID: message))
    }
}
