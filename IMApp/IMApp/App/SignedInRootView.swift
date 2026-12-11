import IMCore
import IMClientKit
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
    private struct InvitationPresentationKey: Equatable {
        let url: URL?
        let isActive: Bool
    }
    private struct NotificationPresentationKey: Equatable {
        let route: ConversationRoute?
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
    @State private var rootNavigation = RootNavigationStore()
    @State private var signedInProfilePageID = UUID()
    @State private var conversationQuery = ""
    @State private var isConversationSearchPresented = false

    @ViewBuilder
    private var conversationToolsMenu: some View {
        Menu {
            Section("发起聊天") {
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
            Section("查找内容") {
                Button(conversationStore.isShowingArchived ? "返回消息列表" : "隐藏的聊天", systemImage: conversationStore.isShowingArchived ? "tray" : "eye.slash") {
                    Task { await conversationStore.toggleArchivedConversations() }
                }
                .accessibilityIdentifier("im.conversation.archive-toggle")
                Button("搜索消息", systemImage: "magnifyingglass") {
                    rootNavigation.request(.search)
                }
                .accessibilityIdentifier("im.message.search")
                Button("收藏", systemImage: "star") {
                    rootNavigation.request(.favorites)
                }
                .accessibilityIdentifier("im.message.favorites")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("会话工具")
        .accessibilityHint("打开隐藏的聊天、搜索和收藏")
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
            },
            onConversationDisappear: { token in
                appStore.markConversationDisappeared(token: token)
            }
        )
    }

    var body: some View {
        @Bindable var contactsStore = contactsStore
        NavigationStack(path: rootNavigation.pathBinding) {
            TabView(selection: rootNavigation.tabBinding) {
                ConversationListView(
                    store: conversationStore,
                    localE2EConversationLaunchFixture: localE2EConversationLaunchFixture,
                    rootNavigation: rootNavigation,
                    conversationQuery: $conversationQuery,
                    isSearchPresented: isConversationSearchPresented
                )
                .environment(\.userInteractionContext, .init(contacts: contactsStore, conversations: conversationStore, navigation: rootNavigation))
                .tabItem { Label("消息", systemImage: "message") }
                .tag(RootNavigationStore.Tab.conversations)

                ContactsRootView(store: contactsStore, rootNavigation: rootNavigation)
                    .environment(\.userInteractionContext, .init(contacts: contactsStore, conversations: conversationStore, navigation: rootNavigation))
                    .tabItem { Label("联系人", systemImage: "person.2") }
                    .badge(contactsStore.incomingRequestCount)
                    .tag(RootNavigationStore.Tab.contacts)

                AccountHomeView(
                    displayName: publicIdentitySettingsStore?.displayName ?? "我的资料",
                    handle: publicIdentitySettingsStore?.handle ?? "",
                    avatarKey: publicIdentitySettingsStore?.profileUserID.map { .init(userID: $0, context: .relationship) },
                    avatar: publicIdentitySettingsStore?.currentAvatar,
                    canOpenPublicIdentity: publicIdentitySettingsStore != nil,
                    canOpenDevices: deviceSessionsStore != nil,
                    canOpenSecurity: passwordLifecycleClient != nil,
                    openPublicIdentity: { isPresentingPublicIdentity = true },
                    openDevices: { rootNavigation.push(AccountRoute.deviceSessions) },
                    openPrivacy: { rootNavigation.push(AccountRoute.privacy) },
                    openSecurity: { rootNavigation.push(AccountRoute.accountSecurity) },
                    openFavorites: { rootNavigation.push(AccountRoute.favorites) },
                    openSettings: { rootNavigation.push(AccountRoute.settings) }
                )
                .task { await publicIdentitySettingsStore?.load() }
                .tabItem { Label("我的", systemImage: "person.crop.circle") }
                .tag(RootNavigationStore.Tab.account)
            }
            .navigationTitle(rootNavigation.selectedTab == .conversations ? (conversationStore.isShowingArchived ? "隐藏的聊天" : "消息") : rootNavigation.selectedTab == .contacts ? "联系人" : "我的")
            .platformInlineNavigationTitle()
            .background {
                if rootNavigation.selectedTab == .conversations {
                    Color.clear.platformSearchable(
                        text: $conversationQuery,
                        isPresented: $isConversationSearchPresented,
                        prompt: "搜索会话或聊天记录",
                        alwaysVisible: true
                    )
                } else if rootNavigation.selectedTab == .contacts {
                    Color.clear.platformSearchable(
                        text: $contactsStore.searchQuery,
                        prompt: "搜索好友",
                        alwaysVisible: true
                    )
                }
            }
            .onChange(of: rootNavigation.selectedTab) { _, tab in
                if tab != .conversations && conversationQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    isConversationSearchPresented = false
                }
            }
            .toolbar {
                #if DEBUG
                if rootNavigation.selectedTab == .conversations {
                    ToolbarItem(placement: .platformTopBarLeading) {
                        ConversationSimulatorToolbarButton(simulator: conversationSimulator) {
                            isShowingSimulatorSheet = true
                        }
                    }
                }
                #endif
                if rootNavigation.selectedTab == .conversations {
                    ToolbarItem(placement: .principal) {
                        ConnectionStatusButton(
                            presentation: .init(
                                coverage: appStore.realtimeCoverage,
                                accountWorkPaused: appStore.accountWorkPaused,
                                isResumingAccountWork: appStore.isResumingAccountWork
                            ),
                            navigationTitle: conversationStore.isShowingArchived ? "隐藏的聊天" : "消息",
                            onResume: { Task { await appStore.resumeAccountWork() } }
                        )
                    }
                }
                if rootNavigation.selectedTab == .conversations {
                    ToolbarItemGroup(placement: .platformTopBarTrailing) {
                        conversationToolsMenu
                        Button("新建私聊", systemImage: "square.and.pencil") {
                            rootNavigation.request(.newDirect)
                        }
                        .accessibilityIdentifier("im.conversation.new-direct")
                    }
                } else if rootNavigation.selectedTab == .contacts {
                    ToolbarItem(placement: .platformTopBarTrailing) {
                        Button {
                            rootNavigation.push(ContactsRoute.addFriend)
                        } label: {
                            Label("添加好友", systemImage: "person.badge.plus")
                        }
                        .accessibilityIdentifier("im.contacts.add")
                    }
                }
            }
            .conversationDestinations(conversationNavigationDependencies)
            .navigationDestination(for: ContactsRoute.self) { route in
                switch route {
                case .groups:
                    GroupDirectoryView(store: conversationStore.makeGroupDirectoryStore(), conversations: conversationStore,
                        navigation: rootNavigation, invitations: groupInvitationStore)
                case .requests: FriendRequestsView(store: contactsStore)
                case .addFriend: AddFriendView(store: contactsStore)
                case .contact(let userID):
                    UserProfileSheet(key: .init(userID: userID, context: .relationship), usesNavigationStack: false)
                }
            }
            .navigationDestination(for: AccountRoute.self) { route in
                switch route {
                case .favorites:
                    FavoriteMessagesSheet(store: conversationStore, usesNavigationStack: false) { favoriteID in
                        rootNavigation.push(AccountRoute.favoriteDetail(favoriteID))
                    }
                case .favoriteDetail(let id):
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
            .task(id: InvitationPresentationKey(url: pendingGroupInvitationURL, isActive: scenePhase == .active)) {
                guard scenePhase == .active,
                      let url = pendingGroupInvitationURL, let invitations = groupInvitationStore else { return }
                // The signed-in presentation owns this work. Cold-start URLs
                // remain pending until its shared invitation sheet host is mounted.
                rootNavigation.select(.conversations)
                Logger(subsystem: "com.stskcxfz.imapp", category: "GroupInvitationRouting")
                    .info("Opening pending invitation on active signed-in presentation")
                await invitations.open(url.absoluteString)
                Logger(subsystem: "com.stskcxfz.imapp", category: "GroupInvitationRouting")
                    .info("Invitation preview returned; cancelled: \(Task.isCancelled, privacy: .public), presenting: \(invitations.isPresentingJoin, privacy: .public)")
                guard !Task.isCancelled, pendingGroupInvitationURL == url else { return }
                pendingGroupInvitationURL = nil
            }
            .task(id: NotificationPresentationKey(route: appStore.pendingNotificationRoute, isActive: scenePhase == .active)) {
                guard scenePhase == .active, let target = appStore.pendingNotificationRoute else { return }
                isPresentingPublicIdentity = false
                rootNavigation.showConversation(target)
                appStore.consumePendingNotificationRoute(target)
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
            }
            #endif
            .sheet(item: presentedSheetBinding) { sheet in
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
        }
        .task(id: ObjectIdentifier(contactsStore)) { await contactsStore.observeProjectionChanges() }
        .task { await conversationStore.observeGroupCreation() }
        .task(id: conversationStore.unmutedUnreadBadgeCount) {
            try? await UNUserNotificationCenter.current().setBadgeCount(conversationStore.unmutedUnreadBadgeCount)
        }
        .authorPresentationPage(context: .list(signedInProfilePageID))
        .environment(\.userInteractionContext, .init(contacts: contactsStore, conversations: conversationStore, navigation: rootNavigation))
    }
}
