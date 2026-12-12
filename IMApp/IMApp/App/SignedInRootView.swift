import IMClientKit
import IMCore
import OSLog
import SwiftUI
import UserNotifications

struct SignedInRootView: View {
    @State private var publicIdentityPath = NavigationPath()

    #if DEBUG
        @State private var conversationSimulator = ConversationListSimulator()
        @State private var isShowingSimulatorSheet = false
    #endif

    @Environment(\.scenePhase) private var scenePhase
    #if !os(macOS)
        @Environment(\.horizontalSizeClass) private var horizontalSizeClass
        @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif
    @State private var windowSize: CGSize = .zero

    private func desiredLayoutMode(hasSystemVerticalBar: Bool) -> RootNavigationStore.LayoutMode {
        #if os(macOS)
            .split
        #else
            DuoLayoutMetrics.layoutMode(
                isRegularHorizontal: horizontalSizeClass == .regular,
                containerWidth: windowSize.width,
                hasSystemVerticalBar: hasSystemVerticalBar
            )
        #endif
    }

    private var isCompactHeightWindow: Bool {
        #if os(macOS)
            false
        #else
            DuoLayoutMetrics.isCompactHeight(
                containerHeight: windowSize.height,
                isCompactVerticalSizeClass: verticalSizeClass == .compact
            )
        #endif
    }

    private struct InvitationPresentationKey: Equatable {
        let url: URL?
        let isActive: Bool
    }

    private struct NotificationPresentationKey: Equatable {
        let route: PushNotificationAlertPayload?
        let isActive: Bool
    }

    private enum PresentedSheet: String, Identifiable {
        case publicIdentity
        case joinGroup

        var id: String { rawValue }
    }

    let appStore: AppStore
    let conversationStore: ConversationListStore
    let contactsStore: ContactsStore
    let privacySettingsStore: PrivacySettingsStore
    let userBlockSettingsStore: UserBlockSettingsStore?
    let publicIdentitySettingsStore: PublicIdentitySettingsStore?
    let deviceSessionsStore: DeviceSessionsStore?
    let groupInvitationStore: GroupInvitationStore?
    @Binding var pendingGroupInvitationURL: URL?
    let localE2EConversationLaunchFixture: LiveLocalAccountE2EConversationLaunchFixture?
    let passwordLifecycleClient: PasswordLifecycleClient?
    let signOut: @MainActor @Sendable () async -> Void
    @State private var signOutTask: Task<Void, Never>?
    @State private var isPresentingPublicIdentity = false

    private var presentedSheetBinding: Binding<PresentedSheet?> {
        Binding(
            get: {
                if groupInvitationStore?.isPresentingJoin == true { return .joinGroup }
                return isPresentingPublicIdentity ? .publicIdentity : nil
            },
            set: { value in
                switch value {
                case .publicIdentity:
                    isPresentingPublicIdentity = true
                case .joinGroup:
                    break
                case nil:
                    isPresentingPublicIdentity = false
                    if groupInvitationStore?.isPresentingJoin == true {
                        groupInvitationStore?.dismissJoin()
                    }
                }
            }
        )
    }

    @State private var rootNavigation: RootNavigationStore = {
        #if os(macOS)
            RootNavigationStore(layoutMode: .split)
        #else
            RootNavigationStore(layoutMode: .compact)
        #endif
    }()

    @State private var signedInProfilePageID = UUID()

    @ViewBuilder
    private var conversationToolsMenu: some View {
        Menu {
            Section("发起聊天") {
                Button("新建私聊", systemImage: "square.and.pencil") {
                    rootNavigation.request(.newDirect)
                }
                .accessibilityIdentifier("im.conversation.new-direct")
                Button("新建群聊", systemImage: "person.2") {
                    rootNavigation.request(.newGroup)
                }
                .accessibilityIdentifier("im.conversation.new-group")
                if let groupInvitationStore {
                    Button("加入群聊", systemImage: "qrcode.viewfinder") {
                        groupInvitationStore.isPresentingJoin = true
                    }
                    .accessibilityIdentifier("im.group-join.open")
                }
            }
            Section {
                if conversationStore.hasMessageSearcher {
                    Button("搜索消息", systemImage: "magnifyingglass") {
                        rootNavigation.request(.search)
                    }
                    .accessibilityIdentifier("im.message.search")
                }
                Button(conversationStore.isShowingArchived ? "返回消息列表" : "隐藏的聊天",
                       systemImage: conversationStore.isShowingArchived ? "tray" : "eye.slash") {
                    Task { await conversationStore.toggleArchivedConversations() }
                }
                .accessibilityIdentifier("im.conversation.archive-toggle")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("会话工具")
        .accessibilityHint("发起聊天、查找消息或切换聊天列表")
        .accessibilityIdentifier("im.conversation.tools")
    }

    private var conversationNavigationDependencies: ConversationNavigationDependencies {
        .init(
            conversationStore: conversationStore,
            groupInvitationStore: groupInvitationStore,
            navigation: rootNavigation,
            fixtureRoomID: rootNavigation.fixtureRoomID,
            fixtureInitialMessage: localE2EConversationLaunchFixture?.initialMessage,
            fixtureInitialMentionHandles: localE2EConversationLaunchFixture?.initialMentionHandles,
            onConversationAppear: { roomID, token in
                appStore.markConversationVisible(roomID: roomID, token: token)
                conversationStore.markActiveConversationVisible(roomID: roomID.rawValue, token: token)
            },
            onConversationDisappear: { token in
                appStore.markConversationDisappeared(token: token)
                conversationStore.markActiveConversationDisappeared(token: token)
            }
        )
    }

    var body: some View {
        DuoSystemVerticalBarScope { hasSystemVerticalBar in
            let activeLayoutMode = desiredLayoutMode(hasSystemVerticalBar: hasSystemVerticalBar)
            Group {
                if activeLayoutMode == .split {
                    splitShell
                } else {
                    compactShell
                }
            }
            .onAppear {
                rootNavigation.setLayoutMode(activeLayoutMode)
                conversationStore.setSceneActive(scenePhase == .active)
            }
            .onChange(of: activeLayoutMode) { _, nextMode in
                rootNavigation.setLayoutMode(nextMode)
            }
            .onChange(of: scenePhase) { _, nextPhase in
                conversationStore.setSceneActive(nextPhase == .active)
            }
        }
        .observeIMWindowSize { windowSize = $0 }
        .environment(\.imWindowSize, windowSize)
        .environment(\.isCompactHeightWindow, isCompactHeightWindow)
        .task(id: InvitationPresentationKey(url: pendingGroupInvitationURL, isActive: scenePhase == .active)) {
            guard scenePhase == .active,
                  let url = pendingGroupInvitationURL, let invitations = groupInvitationStore else { return }
            // The signed-in presentation owns this work. Cold-start URLs
            // remain pending until its shared invitation sheet host is mounted.
            rootNavigation.select(.conversations)
            rootNavigation.ensureSplitSidebarVisible()
            Logger(subsystem: "com.stskcxfz.imapp", category: "GroupInvitationRouting")
                .info("Opening pending invitation on active signed-in presentation")
            await invitations.open(url.absoluteString)
            Logger(subsystem: "com.stskcxfz.imapp", category: "GroupInvitationRouting")
                .info("Invitation preview returned; cancelled: \(Task.isCancelled, privacy: .public), presenting: \(invitations.isPresentingJoin, privacy: .public)")
            guard !Task.isCancelled, pendingGroupInvitationURL == url else { return }
            pendingGroupInvitationURL = nil
        }
        .task(id: NotificationPresentationKey(route: appStore.pendingNotificationRoute, isActive: scenePhase == .active)) {
            guard !Task.isCancelled, scenePhase == .active, let target = appStore.consumePendingNotificationRoute(for: conversationStore) else { return }
            isPresentingPublicIdentity = false
            rootNavigation.showConversation(target)
        }
        .onDisappear {
            signOutTask?.cancel()
            #if DEBUG
                conversationSimulator.stop()
            #endif
        }
        #if DEBUG
        .sheet(isPresented: $isShowingSimulatorSheet) {
                ConversationSimulationSheet(simulator: conversationSimulator, store: conversationStore)
                    .platformSheetFrame(minWidth: 440, idealWidth: 480, minHeight: 420, idealHeight: 500)
            }
        #endif
            .sheet(item: presentedSheetBinding) { sheet in
                Group {
                    switch sheet {
                    case .joinGroup:
                        if let groupInvitationStore { GroupJoinSheet(store: groupInvitationStore) }
                    case .publicIdentity:
                        if let publicIdentitySettingsStore {
                            NavigationStack(path: $publicIdentityPath) {
                                PublicIdentitySettingsView(store: publicIdentitySettingsStore)
                                    .toolbar {
                                        ToolbarItem(placement: .confirmationAction) {
                                            Button("完成") { isPresentingPublicIdentity = false }
                                                .accessibilityIdentifier("im.identity.done")
                                        }
                                    }
                            }
                        }
                    }
                }
                .platformSheetFrame(minWidth: 460, idealWidth: 520, minHeight: 460, idealHeight: 560)
            }
            .task { await publicIdentitySettingsStore?.load() }
            .task(id: ObjectIdentifier(contactsStore)) { await contactsStore.observeProjectionChanges() }
            .task { await conversationStore.observeGroupCreation() }
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                await conversationStore.observeUnreadBadge { count in
                    guard !Task.isCancelled, appStore.conversationStore === conversationStore else { return }
                    try? await UNUserNotificationCenter.current().setBadgeCount(count)
                }
            }
            .authorPresentationPage(context: .list(signedInProfilePageID))
            .environment(\.userInteractionContext, .init(contacts: contactsStore, conversations: conversationStore, navigation: rootNavigation))
    }

    private var compactShell: some View {
        NavigationStack(path: rootNavigation.pathBinding) {
            TabView(selection: rootNavigation.tabBinding) {
                ConversationListView(
                    store: conversationStore,
                    localE2EConversationLaunchFixture: localE2EConversationLaunchFixture,
                    rootNavigation: rootNavigation
                )
                .tabItem { Label("消息", systemImage: "message") }
                .tag(RootNavigationStore.Tab.conversations)

                ContactsRootView(store: contactsStore, rootNavigation: rootNavigation)
                    .tabItem { Label("联系人", systemImage: "person.2") }
                    .badge(contactsStore.incomingRequestCount)
                    .tag(RootNavigationStore.Tab.contacts)

                accountHomeView
                    .tabItem { Label("我的", systemImage: "person.crop.circle") }
                    .tag(RootNavigationStore.Tab.account)
            }
            .navigationTitle(currentSidebarTitle)
            .platformInlineNavigationTitle()
            .duoRootVerticalBarCompression()
            .toolbar { primaryToolbarContent(isSplit: false) }
            .conversationDestinations(conversationNavigationDependencies)
            .navigationDestination(for: ContactsRoute.self) { contactsDestination($0) }
            .navigationDestination(for: AccountRoute.self) { accountDestination($0) }
        }
    }

    private var splitShell: some View {
        let sidebarWidths = DuoLayoutMetrics.splitSidebarWidths(for: windowSize.width)
        return NavigationSplitView(columnVisibility: rootNavigation.splitColumnVisibilityBinding) {
            HStack(spacing: 0) {
                SplitNavigationRail(
                    selectedTab: rootNavigation.selectedTab,
                    unreadConversationCount: conversationStore.unmutedUnreadBadgeCount,
                    incomingFriendRequestCount: contactsStore.incomingRequestCount,
                    avatarKey: publicIdentitySettingsStore?.profileUserID.map { .init(userID: $0, context: .relationship) },
                    avatar: publicIdentitySettingsStore?.currentAvatar,
                    displayName: publicIdentitySettingsStore?.displayName ?? "我的资料",
                    canOpenPublicIdentity: publicIdentitySettingsStore != nil,
                    onSelectTab: { tab in
                        rootNavigation.select(tab)
                        rootNavigation.ensureSplitSidebarVisible()
                    },
                    onOpenPublicIdentity: {
                        isPresentingPublicIdentity = true
                    }
                )
                Divider()
                splitSidebarContent
            }
            .navigationTitle(currentSidebarTitle)
            .platformInlineNavigationTitle()
            .toolbar { primaryToolbarContent(isSplit: true) }
            .navigationSplitViewColumnWidth(
                min: sidebarWidths.min,
                ideal: sidebarWidths.ideal,
                max: sidebarWidths.max
            )
        } detail: {
            splitDetailContent
        }
        .navigationSplitViewStyle(.balanced)
    }

    @ViewBuilder
    private var splitSidebarContent: some View {
        switch rootNavigation.selectedTab {
        case .conversations:
            ConversationListView(
                store: conversationStore,
                localE2EConversationLaunchFixture: localE2EConversationLaunchFixture,
                rootNavigation: rootNavigation
            )
        case .contacts:
            ContactsRootView(store: contactsStore, rootNavigation: rootNavigation)
        case .account:
            accountHomeView
        }
    }

    @ViewBuilder
    private var splitDetailContent: some View {
        switch rootNavigation.selectedTab {
        case .conversations:
            NavigationStack(path: rootNavigation.conversationDetailPathBinding) {
                conversationSplitDetailRoot
                    .conversationDestinations(conversationNavigationDependencies)
                    .navigationDestination(for: ContactsRoute.self) { contactsDestination($0) }
                    .navigationDestination(for: AccountRoute.self) { accountDestination($0) }
            }
        case .contacts:
            NavigationStack(path: rootNavigation.contactsDetailPathBinding) {
                contactsSplitDetailRoot
                    .conversationDestinations(conversationNavigationDependencies)
                    .navigationDestination(for: ContactsRoute.self) { contactsDestination($0) }
                    .navigationDestination(for: AccountRoute.self) { accountDestination($0) }
            }
        case .account:
            NavigationStack(path: rootNavigation.accountDetailPathBinding) {
                accountSplitDetailRoot
                    .conversationDestinations(conversationNavigationDependencies)
                    .navigationDestination(for: ContactsRoute.self) { contactsDestination($0) }
                    .navigationDestination(for: AccountRoute.self) { accountDestination($0) }
            }
        }
    }

    @ViewBuilder
    private var conversationSplitDetailRoot: some View {
        switch rootNavigation.conversationSelection {
        case let .room(route):
            HostedConversationDetailView(dependencies: conversationNavigationDependencies, route: route)
                .id(route.roomID)
        case let .localDirect(route):
            if let service = conversationStore.localDirectConversationService,
               let operationID = route.operationID.uuidValue {
                HostedLocalDirectConversationView(
                    dependencies: conversationNavigationDependencies,
                    operationID: operationID,
                    service: service
                )
            } else {
                SplitDetailPlaceholderView(tab: .conversations)
            }
        case let .roomMessageSearch(route):
            HostedConversationRoomMessageSearchView(dependencies: conversationNavigationDependencies, route: route)
        case nil:
            SplitDetailPlaceholderView(tab: .conversations)
        }
    }

    @ViewBuilder
    private var contactsSplitDetailRoot: some View {
        if let route = rootNavigation.contactsSelection {
            contactsDestination(route)
        } else {
            SplitDetailPlaceholderView(tab: .contacts)
        }
    }

    @ViewBuilder
    private var accountSplitDetailRoot: some View {
        if let route = rootNavigation.accountSelection {
            accountDestination(route)
        } else {
            SplitDetailPlaceholderView(tab: .account)
        }
    }

    private var accountHomeView: some View {
        AccountHomeView(
            displayName: publicIdentitySettingsStore?.displayName ?? "我的资料",
            handle: publicIdentitySettingsStore?.handle ?? "",
            avatarKey: publicIdentitySettingsStore?.profileUserID.map { .init(userID: $0, context: .relationship) },
            avatar: publicIdentitySettingsStore?.currentAvatar,
            selectedRoute: rootNavigation.highlightedAccountRoute,
            canOpenPublicIdentity: publicIdentitySettingsStore != nil,
            canOpenDevices: deviceSessionsStore != nil,
            canOpenSecurity: passwordLifecycleClient != nil,
            openPublicIdentity: { isPresentingPublicIdentity = true },
            openDevices: { rootNavigation.push(AccountRoute.deviceSessions) },
            openPrivacy: { rootNavigation.push(AccountRoute.privacy) },
            openSecurity: { rootNavigation.push(AccountRoute.accountSecurity) },
            openFavorites: { rootNavigation.push(AccountRoute.favorites) },
            openResources: { rootNavigation.push(AccountRoute.resources) },
            openSettings: { rootNavigation.push(AccountRoute.settings) }
        )
    }

    private var currentSidebarTitle: String {
        switch rootNavigation.selectedTab {
        case .conversations: conversationStore.isShowingArchived ? "隐藏的聊天" : "消息"
        case .contacts: "联系人"
        case .account: "我的"
        }
    }

    private var connectionStatusNavigationTitle: String? {
        #if os(macOS)
        nil
        #else
        conversationStore.isShowingArchived ? "隐藏的聊天" : "消息"
        #endif
    }

    @ToolbarContentBuilder
    private func primaryToolbarContent(isSplit: Bool) -> some ToolbarContent {
        let actionPlacement: ToolbarItemPlacement = isSplit ? .platformTopBarLeading : .platformTopBarTrailing
        if rootNavigation.selectedTab == .conversations {
            ToolbarItem(placement: .principal) {
                ConnectionStatusButton(
                    presentation: .init(
                        coverage: appStore.realtimeCoverage,
                        accountWorkPaused: appStore.accountWorkPaused,
                        isResumingAccountWork: appStore.isResumingAccountWork
                    ),
                    navigationTitle: connectionStatusNavigationTitle,
                    onResume: { Task { await appStore.resumeAccountWork() } }
                )
            }
            .duoHorizontalOnlyAxis()
            ToolbarItem(placement: actionPlacement) {
                conversationToolsMenu
            }
            .duoVerticalPreferredAxis()
            #if DEBUG
                ToolbarItem(placement: .platformTopBarLeading) {
                    ConversationSimulatorToolbarButton(simulator: conversationSimulator) {
                        isShowingSimulatorSheet = true
                    }
                }
            #endif
        } else if rootNavigation.selectedTab == .contacts {
            ToolbarItem(placement: actionPlacement) {
                Button {
                    rootNavigation.push(ContactsRoute.addFriend)
                } label: {
                    Label("添加好友", systemImage: "person.badge.plus")
                }
                .accessibilityIdentifier("im.contacts.add")
            }
            .duoVerticalPreferredAxis()
        }
    }

    @ViewBuilder
    private func contactsDestination(_ route: ContactsRoute) -> some View {
        switch route {
        case .groups:
            GroupDirectoryView(
                store: conversationStore.makeGroupDirectoryStore(),
                conversations: conversationStore,
                navigation: rootNavigation,
                invitations: groupInvitationStore
            )
        case .requests:
            FriendRequestsView(store: contactsStore)
        case .addFriend:
            AddFriendView(store: contactsStore)
        case let .contact(userID):
            UserProfileSheet(key: .init(userID: userID, context: .relationship), usesNavigationStack: false)
                .id(userID)
        }
    }

    @ViewBuilder
    private func accountDestination(_ route: AccountRoute) -> some View {
        switch route {
        case .resources:
            if let library = appStore.resourceLibrary {
                AccountResourceHome(library: library)
            } else {
                ContentUnavailableView("文件与存储暂不可用", systemImage: "folder.badge.questionmark")
            }
        case .favorites:
            FavoriteMessagesSheet(store: conversationStore, usesNavigationStack: false) { favoriteID in
                rootNavigation.push(AccountRoute.favoriteDetail(favoriteID))
            }
        case let .favoriteDetail(id):
            FavoriteDetailPage(id: id, store: conversationStore)
        case .privacy:
            PrivacySettingsView(
                store: privacySettingsStore,
                userBlockSettingsStore: userBlockSettingsStore
            )
        case .deviceSessions:
            if let deviceSessionsStore {
                DeviceSessionsView(
                    store: deviceSessionsStore,
                    exitConfirmation: appStore.deviceRevocationPresentation,
                    retryExitConfirmation: { await appStore.retryDeviceRevocation() }
                )
            }
        case .accountSecurity:
            if let passwordLifecycleClient {
                AccountSecurityView(
                    client: passwordLifecycleClient,
                    isModal: false,
                    passwordChanged: signOut
                )
            }
        case .settings:
            AccountSettingsView(isSigningOut: signOutTask != nil) {
                guard signOutTask == nil else { return }
                signOutTask = Task {
                    await signOut()
                    guard !Task.isCancelled else { return }
                    signOutTask = nil
                }
            }
        }
    }
}
