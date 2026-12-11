#if os(iOS)
import IMCore
import SwiftUI
import Testing
import UIKit
@testable import IMApp

@MainActor
@Suite("root navigation searchable layout")
struct RootNavigationSearchTests {
    private struct ProbeHost: View {
        @State var tab: Int = 0
        @State var path = NavigationPath()
        @State var query0 = ""
        @State var query1 = ""
        let onReady: (Binding<Int>, Binding<NavigationPath>) -> Void

        var body: some View {
            NavigationStack(path: $path) {
                TabView(selection: $tab) {
                    ScrollView {
                        LazyVStack {
                            ForEach(0..<30, id: \.self) { i in
                                Text("Row \(i)").frame(height: 60)
                            }
                        }
                    }
                    .tabItem { Label("消息", systemImage: "message") }
                    .tag(0)

                    List(0..<30, id: \.self) { i in Text("Contact \(i)") }
                        .tabItem { Label("联系人", systemImage: "person.2") }
                        .tag(1)

                    List { Text("Account") }
                        .tabItem { Label("我的", systemImage: "person") }
                        .tag(2)
                }
                .navigationTitle(tab == 0 ? "消息" : tab == 1 ? "联系人" : "我的")
                .navigationBarTitleDisplayMode(.inline)
                .background {
                    if tab == 0 {
                        Color.clear.platformSearchable(text: $query0, prompt: "搜索会话或聊天记录", alwaysVisible: true)
                    } else if tab == 1 {
                        Color.clear.platformSearchable(text: $query1, prompt: "搜索好友", alwaysVisible: true)
                    }
                }
                .navigationDestination(for: String.self) { title in
                    Text(title).navigationTitle(title)
                }
            }
            .onAppear { onReady($tab, $path) }
        }
    }

    @Test("外层全局 NavigationStack + TabView 背景挂载 searchable 的导航栏与搜索栏状态")
    func outerNavigationStackShowsNavBarAndPerTabSearchable() async throws {
        var tabBinding: Binding<Int>?
        var pathBinding: Binding<NavigationPath>?
        let host = UIHostingController(rootView: ProbeHost { t, p in
            tabBinding = t
            pathBinding = p
        })
        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(400))

        func findNav(in vc: UIViewController) -> UINavigationController? {
            if let nav = vc as? UINavigationController { return nav }
            for child in vc.children {
                if let found = findNav(in: child) { return found }
            }
            return nil
        }

        let nav = try #require(findNav(in: host))
        let rootVC = try #require(nav.viewControllers.first)
        print("TAB0 navHidden=\(nav.isNavigationBarHidden) navFrame=\(nav.navigationBar.frame) searchController=\(String(describing: rootVC.navigationItem.searchController)) placeholder=\(rootVC.navigationItem.searchController?.searchBar.placeholder ?? "nil") hidesWhenScrolling=\(rootVC.navigationItem.hidesSearchBarWhenScrolling)")
        #expect(!nav.isNavigationBarHidden)
        #expect(rootVC.navigationItem.searchController != nil)
        #expect(rootVC.navigationItem.searchController?.searchBar.placeholder == "搜索会话或聊天记录")
        #expect(rootVC.navigationItem.hidesSearchBarWhenScrolling == false)

        tabBinding?.wrappedValue = 1
        try await Task.sleep(for: .milliseconds(200))
        print("TAB1 navHidden=\(nav.isNavigationBarHidden) searchController=\(String(describing: rootVC.navigationItem.searchController)) placeholder=\(rootVC.navigationItem.searchController?.searchBar.placeholder ?? "nil")")
        #expect(rootVC.navigationItem.searchController != nil)
        #expect(rootVC.navigationItem.searchController?.searchBar.placeholder == "搜索好友")
        #expect(rootVC.navigationItem.hidesSearchBarWhenScrolling == false)

        tabBinding?.wrappedValue = 2
        try await Task.sleep(for: .milliseconds(200))
        print("TAB2 navHidden=\(nav.isNavigationBarHidden) searchController=\(String(describing: rootVC.navigationItem.searchController))")
        #expect(rootVC.navigationItem.searchController == nil)

        tabBinding?.wrappedValue = 0
        try await Task.sleep(for: .milliseconds(200))
        pathBinding?.wrappedValue.append("二级页")
        try await Task.sleep(for: .milliseconds(300))
        print("PUSHED count=\(nav.viewControllers.count) topTitle=\(nav.topViewController?.navigationItem.title ?? "nil") navHidden=\(nav.isNavigationBarHidden)")
        #expect(nav.viewControllers.count == 2)
        #expect(!nav.isNavigationBarHidden)

        window.isHidden = true
    }

    @Test("个人页路由压栈与返回保持全局栈深度一致")
    func accountRoutesPushAndPopOnRootNavigation() {
        let navigation = RootNavigationStore()
        navigation.select(.account)

        navigation.push(AccountRoute.favorites)
        navigation.push(AccountRoute.favoriteDetail(UUID()))
        #expect(navigation.selectedTab == .account)
        #expect(navigation.path.count == 2)

        navigation.popLast()
        #expect(navigation.path.count == 1)

        navigation.popLast()
        #expect(navigation.path.count == 0)

        for route in [AccountRoute.privacy, .deviceSessions, .accountSecurity, .settings] {
            navigation.push(route)
            #expect(navigation.path.count == 1)
            navigation.popLast()
            #expect(navigation.path.count == 0)
        }
    }

    @Test("会话设置压栈聊天搜索后可一次性回退两层回到聊天室")
    func chatSearchPopTwoReturnsToConversation() {
        let navigation = RootNavigationStore()
        navigation.push(ConversationRoute(roomID: .init(uuid: UUID())))
        navigation.push(ConversationDetailDestination.settings)
        navigation.push(ConversationDetailDestination.chatSearch)
        #expect(navigation.path.count == 3)

        navigation.pop(2)
        #expect(navigation.path.count == 1)
    }

    @Test("分栏模式各 Tab 独立保留选中项与详情子栈，且支持单栏↔分栏切换同步")
    func splitModePreservesPerTabSelectionDetailStackAndLayoutTransitions() {
        let navigation = RootNavigationStore(layoutMode: .split)
        let roomA = RoomID(uuid: UUID())
        let roomB = RoomID(uuid: UUID())
        let contactID = UserID(uuid: UUID())

        // 1. 消息 Tab 选中会话并压入二级详情栈（设置 -> 聊天记录搜索），pop(2) 回到会话根视图
        navigation.pushConversation(.init(roomID: roomA))
        #expect(navigation.highlightedConversationRoomID == roomA.rawValue)
        #expect(navigation.conversationDetailPath.count == 0)

        navigation.push(ConversationDetailDestination.settings)
        navigation.push(ConversationDetailDestination.chatSearch)
        #expect(navigation.conversationDetailPath.count == 2)
        navigation.pop(2)
        #expect(navigation.conversationDetailPath.count == 0)
        #expect(navigation.highlightedConversationRoomID == roomA.rawValue)

        // 2. 切去联系人 / 我的 Tab 各自独立选中，再切回消息仍保留 roomA
        navigation.select(.contacts)
        navigation.push(ContactsRoute.contact(contactID))
        #expect(navigation.highlightedContactsRoute == .contact(contactID))

        navigation.select(.account)
        navigation.push(AccountRoute.favorites)
        navigation.push(AccountRoute.favoriteDetail(UUID()))
        #expect(navigation.highlightedAccountRoute == .favorites)
        #expect(navigation.accountDetailPath.count == 1)

        navigation.select(.conversations)
        #expect(navigation.highlightedConversationRoomID == roomA.rawValue)

        // 3. 切换会话 B 清空子栈；归档/隐藏后自动清空右栏选中
        navigation.pushConversation(.init(roomID: roomB))
        #expect(navigation.highlightedConversationRoomID == roomB.rawValue)
        navigation.clearConversationSelection(ifMatching: roomB.rawValue)
        #expect(navigation.conversationSelection == nil)
        #expect(navigation.highlightedConversationRoomID == nil)

        // 4. 分栏 -> 单栏 -> 分栏：当前会话不丢失
        navigation.pushConversation(.init(roomID: roomA))
        navigation.setLayoutMode(.compact)
        #expect(navigation.path.count == 1)
        #expect(navigation.highlightedConversationRoomID == nil)
        navigation.setLayoutMode(.split)
        #expect(navigation.path.count == 0)
        #expect(navigation.highlightedConversationRoomID == roomA.rawValue)
    }
}
#endif
