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
        let roomA = RoomID(uuid: UUID())
        navigation.push(ConversationRoute(roomID: roomA))
        navigation.push(ConversationDetailDestination.settings(roomID: roomA.rawValue))
        navigation.push(ConversationDetailDestination.chatSearch(roomID: roomA.rawValue))
        #expect(navigation.path.count == 3)

        navigation.returnToMessage("match", in: roomA.rawValue)
        #expect(navigation.path.count == 1)
        #expect(navigation.takeSearchResult(for: "other") == nil)
        #expect(navigation.takeSearchResult(for: roomA.rawValue) == "match")
        #expect(navigation.takeSearchResult(for: roomA.rawValue) == nil)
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

        navigation.push(ConversationDetailDestination.settings(roomID: roomA.rawValue))
        navigation.push(ConversationDetailDestination.chatSearch(roomID: roomA.rawValue))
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

    @Test("iPhone Duo 展开↔合盖双向无损保留深层导航栈（聊天室→设置→搜索、收藏→详情）")
    func duoFoldUnfoldPreservesDeepNavigationStacksLosslessly() {
        let navigation = RootNavigationStore(layoutMode: .compact)
        let roomA = RoomID(uuid: UUID())
        let favoriteID = UUID()

        // 1. 外屏单栏深入：聊天室 -> 会话设置 -> 聊天记录搜索（深度 3）
        navigation.pushConversation(.init(roomID: roomA))
        navigation.push(ConversationDetailDestination.settings(roomID: roomA.rawValue))
        navigation.push(ConversationDetailDestination.chatSearch(roomID: roomA.rawValue))
        #expect(navigation.path.count == 3)

        // 展开到内屏横屏分栏：左栏高亮 roomA，右栏详情子栈完整保留 2 层（设置 -> 聊天记录搜索）
        navigation.setLayoutMode(.split)
        #expect(navigation.path.count == 0)
        #expect(navigation.highlightedConversationRoomID == roomA.rawValue)
        #expect(navigation.conversationDetailPath.count == 2)

        // 再合盖/竖屏回单栏：单栏栈完整还原 3 层（聊天室 -> 设置 -> 聊天记录搜索）
        navigation.setLayoutMode(.compact)
        #expect(navigation.path.count == 3)
        #expect(navigation.conversationDetailPath.count == 0)

        // 单栏下点击搜索结果回退 2 层回到聊天室，再展开仍保持右栏在聊天室根页
        navigation.pop(2)
        #expect(navigation.path.count == 1)
        navigation.setLayoutMode(.split)
        #expect(navigation.highlightedConversationRoomID == roomA.rawValue)
        #expect(navigation.conversationDetailPath.count == 0)

        // 2. 分栏下切到「我的 -> 收藏 -> 收藏详情」，合盖再展开不丢失收藏详情
        navigation.select(.account)
        navigation.push(AccountRoute.favorites)
        navigation.push(AccountRoute.favoriteDetail(favoriteID))
        #expect(navigation.highlightedAccountRoute == .favorites)
        #expect(navigation.accountDetailPath.count == 1)

        navigation.setLayoutMode(.compact)
        #expect(navigation.path.count == 2)
        navigation.setLayoutMode(.split)
        #expect(navigation.highlightedAccountRoute == .favorites)
        #expect(navigation.accountDetailPath.count == 1)
        // 非活跃 Tab（消息）的原选中会话在往返过程中也不受影响
        navigation.select(.conversations)
        #expect(navigation.highlightedConversationRoomID == roomA.rawValue)
    }

    @Test("iPhone Duo 屏幕尺寸策略：外屏与内屏竖屏单栏，内屏横屏分栏，短高屏收紧输入行与媒体气泡")
    func duoLayoutMetricsMatchHardwareDimensions() {
        // 外屏（466×678）→ 单栏 + 短高屏
        #expect(DuoLayoutMetrics.layoutMode(isRegularHorizontal: false, containerWidth: 466, hasSystemVerticalBar: false) == .compact)
        #expect(DuoLayoutMetrics.isCompactHeight(containerHeight: 678, isCompactVerticalSizeClass: false) == true)
        #expect(DuoLayoutMetrics.composerMaxLineLimit(isCompactHeight: true) == 3)
        #expect(DuoLayoutMetrics.mediaBubbleMaxHeight(containerHeight: 678) <= 240)

        // 内屏竖屏展开（669×951）→ 按策略回退单栏
        #expect(DuoLayoutMetrics.layoutMode(isRegularHorizontal: true, containerWidth: 669, hasSystemVerticalBar: false) == .compact)
        #expect(DuoLayoutMetrics.isCompactHeight(containerHeight: 951, isCompactVerticalSizeClass: false) == false)
        #expect(DuoLayoutMetrics.composerMaxLineLimit(isCompactHeight: false) == 5)
        #expect(DuoLayoutMetrics.mediaBubbleMaxHeight(containerHeight: 951) == 320)

        // 内屏横屏展开（951×669）→ 两栏分栏 + 紧凑列宽 + 短高屏
        #expect(DuoLayoutMetrics.layoutMode(isRegularHorizontal: true, containerWidth: 951, hasSystemVerticalBar: false) == .split)
        let duoWidths = DuoLayoutMetrics.splitSidebarWidths(for: 951)
        #expect(duoWidths.ideal == 356)
        #expect(DuoLayoutMetrics.isCompactHeight(containerHeight: 669, isCompactVerticalSizeClass: false) == true)

        // 若系统激活垂直栏，避免与自定义 SplitNavigationRail 双栏叠加
        #expect(DuoLayoutMetrics.layoutMode(isRegularHorizontal: true, containerWidth: 951, hasSystemVerticalBar: true) == .compact)

        // 大屏 iPad（1180×820）→ 标准宽分栏
        #expect(DuoLayoutMetrics.layoutMode(isRegularHorizontal: true, containerWidth: 1180, hasSystemVerticalBar: false) == .split)
        let ipadWidths = DuoLayoutMetrics.splitSidebarWidths(for: 1180)
        #expect(ipadWidths.ideal == 356)
    }
}
#endif
