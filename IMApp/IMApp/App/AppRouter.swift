import Foundation
import IMCore
import SwiftUI
import IMClientKit

@MainActor
@Observable
final class RootNavigationStore {
    enum LayoutMode: Equatable {
        case compact
        case split
    }

    enum Tab: Hashable, CaseIterable {
        case conversations
        case contacts
        case account
    }

    enum ConversationSelection: Hashable {
        case room(ConversationRoute)
        case localDirect(LocalDirectConversationRoute)
        case roomMessageSearch(ConversationMessageSearchRoute)

        var roomID: RoomID? {
            switch self {
            case .room(let route): route.roomID
            case .localDirect: nil
            case .roomMessageSearch(let route): route.roomID
            }
        }
    }

    enum ConversationAction { case newDirect, newGroup, search, favorites }

    private(set) var layoutMode: LayoutMode
    private(set) var conversationAction: ConversationAction?
    private(set) var path = NavigationPath()
    private(set) var selectedTab: Tab = .conversations
    private(set) var fixtureRoomID: String?

    private(set) var conversationSelection: ConversationSelection?
    private(set) var conversationDetailPath = NavigationPath()

    private(set) var contactsSelection: ContactsRoute?
    private(set) var contactsDetailPath = NavigationPath()

    private(set) var accountSelection: AccountRoute?
    private(set) var accountDetailPath = NavigationPath()

    private(set) var splitColumnVisibility: NavigationSplitViewVisibility = .all

    init(layoutMode: LayoutMode = .compact) {
        self.layoutMode = layoutMode
    }

    /// NavigationStack needs a writable path; business code uses the intents below.
    var pathBinding: Binding<NavigationPath> {
        Binding(
            get: { self.path },
            set: {
                self.path = $0
                if $0.isEmpty, self.layoutMode == .compact {
                    self.clearSelection(for: self.selectedTab)
                }
            }
        )
    }

    var tabBinding: Binding<Tab> {
        Binding(get: { self.selectedTab }, set: { self.selectedTab = $0 })
    }

    var splitColumnVisibilityBinding: Binding<NavigationSplitViewVisibility> {
        Binding(get: { self.splitColumnVisibility }, set: { self.splitColumnVisibility = $0 })
    }

    var conversationDetailPathBinding: Binding<NavigationPath> {
        Binding(get: { self.conversationDetailPath }, set: { self.conversationDetailPath = $0 })
    }

    var contactsDetailPathBinding: Binding<NavigationPath> {
        Binding(get: { self.contactsDetailPath }, set: { self.contactsDetailPath = $0 })
    }

    var accountDetailPathBinding: Binding<NavigationPath> {
        Binding(get: { self.accountDetailPath }, set: { self.accountDetailPath = $0 })
    }

    /// 当前分栏模式下选中的会话房间 ID（单栏模式下返回 nil，不常驻高亮）。
    var highlightedConversationRoomID: String? {
        guard layoutMode == .split, case .room(let route) = conversationSelection else { return nil }
        return route.roomID.rawValue
    }

    var highlightedLocalDirectOperationID: UUID? {
        guard layoutMode == .split, case .localDirect(let route) = conversationSelection else { return nil }
        return route.operationID.uuidValue
    }

    var highlightedContactsRoute: ContactsRoute? {
        guard layoutMode == .split else { return nil }
        return contactsSelection
    }

    var highlightedAccountRoute: AccountRoute? {
        guard layoutMode == .split else { return nil }
        return accountSelection
    }

    var activeDetailPathCount: Int {
        switch selectedTab {
        case .conversations: conversationDetailPath.count
        case .contacts: contactsDetailPath.count
        case .account: accountDetailPath.count
        }
    }

    func setLayoutMode(_ newMode: LayoutMode) {
        guard layoutMode != newMode else { return }
        switch newMode {
        case .split:
            layoutMode = .split
            splitColumnVisibility = .all
            // 单栏进入分栏时，当前栈顶一级目标已镜像至对应 Tab 的 selection，清空单栏栈避免重复。
            path = NavigationPath()
        case .compact:
            layoutMode = .compact
            // 分栏切回单栏时，把当前 Tab 的一级 selection 还原到单栏栈中，不中断浏览。
            var restored = NavigationPath()
            switch selectedTab {
            case .conversations:
                switch conversationSelection {
                case .room(let route): restored.append(route)
                case .localDirect(let route): restored.append(route)
                case .roomMessageSearch(let route): restored.append(route)
                case nil: break
                }
            case .contacts:
                if let route = contactsSelection { restored.append(route) }
            case .account:
                if let route = accountSelection { restored.append(route) }
            }
            path = restored
            conversationDetailPath = NavigationPath()
            contactsDetailPath = NavigationPath()
            accountDetailPath = NavigationPath()
        }
    }

    func ensureSplitSidebarVisible() {
        if splitColumnVisibility == .detailOnly {
            splitColumnVisibility = .all
        }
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
        if layoutMode == .split {
            pop(1)
            return
        }
        guard path.count > 0 else { return }
        path.removeLast()
        if path.isEmpty {
            clearSelection(for: selectedTab)
        }
    }

    func pop(_ count: Int) {
        guard count > 0 else { return }
        if layoutMode == .split {
            switch selectedTab {
            case .conversations:
                let clamped = min(count, conversationDetailPath.count)
                if clamped > 0 { conversationDetailPath.removeLast(clamped) }
            case .contacts:
                let clamped = min(count, contactsDetailPath.count)
                if clamped > 0 { contactsDetailPath.removeLast(clamped) }
            case .account:
                let clamped = min(count, accountDetailPath.count)
                if clamped > 0 { accountDetailPath.removeLast(clamped) }
            }
            return
        }
        let clamped = min(count, path.count)
        guard clamped > 0 else { return }
        path.removeLast(clamped)
        if path.isEmpty {
            clearSelection(for: selectedTab)
        }
    }

    func reset() {
        path = NavigationPath()
        conversationSelection = nil
        conversationDetailPath = NavigationPath()
        contactsSelection = nil
        contactsDetailPath = NavigationPath()
        accountSelection = nil
        accountDetailPath = NavigationPath()
        conversationAction = nil
    }

    func clearConversationSelection(ifMatching roomID: String) {
        if conversationSelection?.roomID?.rawValue == roomID {
            conversationSelection = nil
            conversationDetailPath = NavigationPath()
        }
    }

    func setFixtureRoom(_ roomID: String?) {
        fixtureRoomID = roomID
    }

    func push<Route: Hashable>(_ route: Route) {
        if layoutMode == .split {
            if let contactsRoute = route as? ContactsRoute, selectedTab == .contacts {
                contactsSelection = contactsRoute
                contactsDetailPath = NavigationPath()
                return
            }
            if let accountRoute = route as? AccountRoute, selectedTab == .account {
                if case .favoriteDetail = accountRoute {
                    accountDetailPath.append(accountRoute)
                } else {
                    accountSelection = accountRoute
                    accountDetailPath = NavigationPath()
                }
                return
            }
            if let searchRoute = route as? ConversationMessageSearchRoute, selectedTab == .conversations {
                conversationSelection = .roomMessageSearch(searchRoute)
                conversationDetailPath = NavigationPath()
                return
            }
            appendToActiveDetailPath(route)
            return
        }

        if path.isEmpty {
            mirrorCompactSelection(for: route)
        }
        path.append(route)
    }

    /// In-context navigation keeps the originating tab and every back-stack entry.
    /// Cross-tab shortcuts continue to use showConversation(_:).
    func pushConversation(_ target: ConversationDestination) {
        if layoutMode == .split {
            if selectedTab == .conversations {
                // 在“房间内搜索命中列表”里点某条消息时压入详情栈，方便返回继续看其他命中；
                // 从会话列表直接点选会话则切换右栏主会话并清空子栈。
                if case .roomMessageSearch = conversationSelection {
                    appendConversation(target, to: &conversationDetailPath)
                } else {
                    conversationSelection = selection(from: target)
                    conversationDetailPath = NavigationPath()
                }
            } else {
                appendConversationToActiveDetailPath(target)
            }
            return
        }

        if path.isEmpty, selectedTab == .conversations {
            conversationSelection = selection(from: target)
        }
        appendConversation(target, to: &path)
    }

    func showConversation(_ target: ConversationDestination) {
        selectedTab = .conversations
        conversationSelection = selection(from: target)
        if layoutMode == .split {
            conversationDetailPath = NavigationPath()
            return
        }
        var destination = NavigationPath()
        appendConversation(target, to: &destination)
        path = destination
    }

    func showConversation(roomID: RoomID, messageID: MessageID? = nil) {
        showConversation(ConversationRoute(roomID: roomID, messageID: messageID))
    }

    func showConversation(_ route: ConversationRoute) {
        showConversation(.room(route))
    }

    func showConversation(roomID: String, messageID: String? = nil) {
        guard let room = try? RoomID(roomID) else { return }
        let message = messageID.flatMap { try? MessageID($0) }
        showConversation(ConversationRoute(roomID: room, messageID: message))
    }

    private func selection(from target: ConversationDestination) -> ConversationSelection {
        switch target {
        case .room(let route): .room(route)
        case .localDirect(let route): .localDirect(route)
        }
    }

    private func appendConversation(_ target: ConversationDestination, to path: inout NavigationPath) {
        switch target {
        case .room(let route): path.append(route)
        case .localDirect(let route): path.append(route)
        }
    }

    private func appendToActiveDetailPath<Route: Hashable>(_ route: Route) {
        switch selectedTab {
        case .conversations: conversationDetailPath.append(route)
        case .contacts: contactsDetailPath.append(route)
        case .account: accountDetailPath.append(route)
        }
    }

    private func appendConversationToActiveDetailPath(_ target: ConversationDestination) {
        switch selectedTab {
        case .conversations: appendConversation(target, to: &conversationDetailPath)
        case .contacts: appendConversation(target, to: &contactsDetailPath)
        case .account: appendConversation(target, to: &accountDetailPath)
        }
    }

    private func mirrorCompactSelection<Route: Hashable>(for route: Route) {
        if let contactsRoute = route as? ContactsRoute, selectedTab == .contacts {
            contactsSelection = contactsRoute
        } else if let accountRoute = route as? AccountRoute, selectedTab == .account {
            if case .favoriteDetail = accountRoute { return }
            accountSelection = accountRoute
        } else if let searchRoute = route as? ConversationMessageSearchRoute, selectedTab == .conversations {
            conversationSelection = .roomMessageSearch(searchRoute)
        } else if let conversationRoute = route as? ConversationRoute, selectedTab == .conversations {
            conversationSelection = .room(conversationRoute)
        }
    }

    private func clearSelection(for tab: Tab) {
        switch tab {
        case .conversations: conversationSelection = nil
        case .contacts: contactsSelection = nil
        case .account: accountSelection = nil
        }
    }
}
