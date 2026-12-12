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

    /// 镜像记录当前导航栈的类型化路由条目，确保折叠屏 `compact ↔ split` 切换时
    /// 所有深层页面（如 聊天室 → 会话设置 → 聊天搜索、收藏 → 收藏详情）双向无损还原。
    private enum NavRoute: Hashable {
        case conversation(ConversationRoute)
        case localDirect(LocalDirectConversationRoute)
        case roomMessageSearch(ConversationMessageSearchRoute)
        case conversationDetail(ConversationDetailDestination)
        case contacts(ContactsRoute)
        case account(AccountRoute)

        init?(anyRoute route: Any) {
            if let value = route as? ConversationRoute {
                self = .conversation(value)
            } else if let value = route as? LocalDirectConversationRoute {
                self = .localDirect(value)
            } else if let value = route as? ConversationMessageSearchRoute {
                self = .roomMessageSearch(value)
            } else if let value = route as? ConversationDetailDestination {
                self = .conversationDetail(value)
            } else if let value = route as? ContactsRoute {
                self = .contacts(value)
            } else if let value = route as? AccountRoute {
                self = .account(value)
            } else {
                return nil
            }
        }

        func append(to path: inout NavigationPath) {
            switch self {
            case .conversation(let route): path.append(route)
            case .localDirect(let route): path.append(route)
            case .roomMessageSearch(let route): path.append(route)
            case .conversationDetail(let route): path.append(route)
            case .contacts(let route): path.append(route)
            case .account(let route): path.append(route)
            }
        }
    }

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

    private var compactMirror: [NavRoute] = []
    private var conversationDetailMirror: [NavRoute] = []
    private var contactsDetailMirror: [NavRoute] = []
    private var accountDetailMirror: [NavRoute] = []

    init(layoutMode: LayoutMode = .compact) {
        self.layoutMode = layoutMode
    }

    /// NavigationStack needs a writable path; business code uses the intents below.
    var pathBinding: Binding<NavigationPath> {
        Binding(
            get: { self.path },
            set: {
                self.path = $0
                if $0.count < self.compactMirror.count {
                    self.compactMirror.removeLast(self.compactMirror.count - $0.count)
                }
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
        Binding(
            get: { self.conversationDetailPath },
            set: {
                self.conversationDetailPath = $0
                if $0.count < self.conversationDetailMirror.count {
                    self.conversationDetailMirror.removeLast(self.conversationDetailMirror.count - $0.count)
                }
            }
        )
    }

    var contactsDetailPathBinding: Binding<NavigationPath> {
        Binding(
            get: { self.contactsDetailPath },
            set: {
                self.contactsDetailPath = $0
                if $0.count < self.contactsDetailMirror.count {
                    self.contactsDetailMirror.removeLast(self.contactsDetailMirror.count - $0.count)
                }
            }
        )
    }

    var accountDetailPathBinding: Binding<NavigationPath> {
        Binding(
            get: { self.accountDetailPath },
            set: {
                self.accountDetailPath = $0
                if $0.count < self.accountDetailMirror.count {
                    self.accountDetailMirror.removeLast(self.accountDetailMirror.count - $0.count)
                }
            }
        )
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
            // 单栏展开为分栏时，无损迁移单栏整条栈：首层映射为当前 Tab 主选中项，后续深层路由还原到对应详情子栈。
            if !compactMirror.isEmpty {
                let first = compactMirror[0]
                let trailing: [NavRoute]
                if promotePrimarySelection(first, for: selectedTab) {
                    trailing = Array(compactMirror.dropFirst())
                } else {
                    trailing = compactMirror
                }
                setDetailRoutes(trailing, for: selectedTab)
            }
            compactMirror = []
            path = NavigationPath()
        case .compact:
            layoutMode = .compact
            // 分栏折叠/收窄回单栏时，把当前 Tab 的主选中项 + 深层详情子栈完整拼回单栏栈，不中断浏览。
            var restoredRoutes: [NavRoute] = []
            if let primary = primaryRoute(for: selectedTab) {
                restoredRoutes.append(primary)
            }
            restoredRoutes.append(contentsOf: detailMirror(for: selectedTab))
            compactMirror = restoredRoutes
            path = buildPath(from: restoredRoutes)
            setDetailRoutes([], for: selectedTab)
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
        if !compactMirror.isEmpty { compactMirror.removeLast() }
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
                if clamped > 0 {
                    conversationDetailPath.removeLast(clamped)
                    conversationDetailMirror.removeLast(min(clamped, conversationDetailMirror.count))
                }
            case .contacts:
                let clamped = min(count, contactsDetailPath.count)
                if clamped > 0 {
                    contactsDetailPath.removeLast(clamped)
                    contactsDetailMirror.removeLast(min(clamped, contactsDetailMirror.count))
                }
            case .account:
                let clamped = min(count, accountDetailPath.count)
                if clamped > 0 {
                    accountDetailPath.removeLast(clamped)
                    accountDetailMirror.removeLast(min(clamped, accountDetailMirror.count))
                }
            }
            return
        }
        let clamped = min(count, path.count)
        guard clamped > 0 else { return }
        path.removeLast(clamped)
        compactMirror.removeLast(min(clamped, compactMirror.count))
        if path.isEmpty {
            clearSelection(for: selectedTab)
        }
    }

    func reset() {
        searchResult = nil
        openRooms.removeAllObjects()
        path = NavigationPath()
        compactMirror = []
        conversationSelection = nil
        conversationDetailPath = NavigationPath()
        conversationDetailMirror = []
        contactsSelection = nil
        contactsDetailPath = NavigationPath()
        contactsDetailMirror = []
        accountSelection = nil
        accountDetailPath = NavigationPath()
        accountDetailMirror = []
        conversationAction = nil
    }

    func clearConversationSelection(ifMatching roomID: String) {
        if conversationSelection?.roomID?.rawValue == roomID {
            conversationSelection = nil
            conversationDetailPath = NavigationPath()
            conversationDetailMirror = []
        }
    }

    func setFixtureRoom(_ roomID: String?) {
        fixtureRoomID = roomID
    }

    // Secondary pages reuse the visible room without retaining closed conversations.
    @ObservationIgnored private let openRooms = NSMapTable<NSString, ConversationDetailStore>.strongToWeakObjects()
    @ObservationIgnored private var searchResult: (roomID: String, messageID: String)?

    func showSettings(for store: ConversationDetailStore) {
        openRooms.setObject(store, forKey: store.roomID as NSString)
        push(ConversationDetailDestination.settings(roomID: store.roomID))
    }

    func openRoom(_ roomID: String) -> ConversationDetailStore? {
        openRooms.object(forKey: roomID as NSString)
    }

    func returnToMessage(_ messageID: String, in roomID: String) {
        searchResult = (roomID, messageID)
        pop(2)
    }

    func takeSearchResult(for roomID: String) -> String? {
        guard searchResult?.roomID == roomID else { return nil }
        defer { searchResult = nil }
        return searchResult?.messageID
    }

    func push<Route: Hashable>(_ route: Route) {
        if layoutMode == .split {
            if let contactsRoute = route as? ContactsRoute, selectedTab == .contacts {
                contactsSelection = contactsRoute
                contactsDetailPath = NavigationPath()
                contactsDetailMirror = []
                return
            }
            if let accountRoute = route as? AccountRoute, selectedTab == .account {
                if case .favoriteDetail = accountRoute {
                    accountDetailPath.append(accountRoute)
                    accountDetailMirror.append(.account(accountRoute))
                } else {
                    accountSelection = accountRoute
                    accountDetailPath = NavigationPath()
                    accountDetailMirror = []
                }
                return
            }
            if let searchRoute = route as? ConversationMessageSearchRoute, selectedTab == .conversations {
                conversationSelection = .roomMessageSearch(searchRoute)
                conversationDetailPath = NavigationPath()
                conversationDetailMirror = []
                return
            }
            appendToActiveDetailPath(route)
            return
        }

        if path.isEmpty {
            mirrorCompactSelection(for: route)
        }
        path.append(route)
        if let mirrored = NavRoute(anyRoute: route) {
            compactMirror.append(mirrored)
        }
    }

    /// In-context navigation keeps the originating tab and every back-stack entry.
    /// Cross-tab shortcuts continue to use showConversation(_:).
    func pushConversation(_ target: ConversationDestination) {
        if layoutMode == .split {
            if selectedTab == .conversations {
                // 在“房间内搜索命中列表”里点某条消息时压入详情栈，方便返回继续看其他命中；
                // 从会话列表直接点选会话则切换右栏主会话并清空子栈。
                if case .roomMessageSearch = conversationSelection {
                    appendConversation(target, to: &conversationDetailPath, mirror: &conversationDetailMirror)
                } else {
                    conversationSelection = selection(from: target)
                    conversationDetailPath = NavigationPath()
                    conversationDetailMirror = []
                }
            } else {
                appendConversationToActiveDetailPath(target)
            }
            return
        }

        if path.isEmpty, selectedTab == .conversations {
            conversationSelection = selection(from: target)
        }
        appendConversation(target, to: &path, mirror: &compactMirror)
    }

    func showConversation(_ target: ConversationDestination) {
        selectedTab = .conversations
        conversationSelection = selection(from: target)
        if layoutMode == .split {
            conversationDetailPath = NavigationPath()
            conversationDetailMirror = []
            return
        }
        var destination = NavigationPath()
        var mirrored: [NavRoute] = []
        appendConversation(target, to: &destination, mirror: &mirrored)
        path = destination
        compactMirror = mirrored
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

    private func appendConversation(
        _ target: ConversationDestination,
        to path: inout NavigationPath,
        mirror: inout [NavRoute]
    ) {
        switch target {
        case .room(let route):
            path.append(route)
            mirror.append(.conversation(route))
        case .localDirect(let route):
            path.append(route)
            mirror.append(.localDirect(route))
        }
    }

    private func appendToActiveDetailPath<Route: Hashable>(_ route: Route) {
        let mirrored = NavRoute(anyRoute: route)
        switch selectedTab {
        case .conversations:
            conversationDetailPath.append(route)
            if let mirrored { conversationDetailMirror.append(mirrored) }
        case .contacts:
            contactsDetailPath.append(route)
            if let mirrored { contactsDetailMirror.append(mirrored) }
        case .account:
            accountDetailPath.append(route)
            if let mirrored { accountDetailMirror.append(mirrored) }
        }
    }

    private func appendConversationToActiveDetailPath(_ target: ConversationDestination) {
        switch selectedTab {
        case .conversations: appendConversation(target, to: &conversationDetailPath, mirror: &conversationDetailMirror)
        case .contacts: appendConversation(target, to: &contactsDetailPath, mirror: &contactsDetailMirror)
        case .account: appendConversation(target, to: &accountDetailPath, mirror: &accountDetailMirror)
        }
    }

    private func buildPath(from routes: [NavRoute]) -> NavigationPath {
        var built = NavigationPath()
        for route in routes {
            route.append(to: &built)
        }
        return built
    }

    private func primaryRoute(for tab: Tab) -> NavRoute? {
        switch tab {
        case .conversations:
            switch conversationSelection {
            case .room(let route): .conversation(route)
            case .localDirect(let route): .localDirect(route)
            case .roomMessageSearch(let route): .roomMessageSearch(route)
            case nil: nil
            }
        case .contacts:
            contactsSelection.map(NavRoute.contacts)
        case .account:
            accountSelection.map(NavRoute.account)
        }
    }

    private func promotePrimarySelection(_ route: NavRoute, for tab: Tab) -> Bool {
        switch (tab, route) {
        case (.conversations, .conversation(let value)):
            conversationSelection = .room(value)
            return true
        case (.conversations, .localDirect(let value)):
            conversationSelection = .localDirect(value)
            return true
        case (.conversations, .roomMessageSearch(let value)):
            conversationSelection = .roomMessageSearch(value)
            return true
        case (.contacts, .contacts(let value)):
            contactsSelection = value
            return true
        case (.account, .account(let value)):
            if case .favoriteDetail = value { return false }
            accountSelection = value
            return true
        default:
            return false
        }
    }

    private func detailMirror(for tab: Tab) -> [NavRoute] {
        switch tab {
        case .conversations: conversationDetailMirror
        case .contacts: contactsDetailMirror
        case .account: accountDetailMirror
        }
    }

    private func setDetailRoutes(_ routes: [NavRoute], for tab: Tab) {
        let built = buildPath(from: routes)
        switch tab {
        case .conversations:
            conversationDetailMirror = routes
            conversationDetailPath = built
        case .contacts:
            contactsDetailMirror = routes
            contactsDetailPath = built
        case .account:
            accountDetailMirror = routes
            accountDetailPath = built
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
        case .conversations:
            conversationSelection = nil
            conversationDetailMirror = []
            conversationDetailPath = NavigationPath()
        case .contacts:
            contactsSelection = nil
            contactsDetailMirror = []
            contactsDetailPath = NavigationPath()
        case .account:
            accountSelection = nil
            accountDetailMirror = []
            accountDetailPath = NavigationPath()
        }
    }
}
