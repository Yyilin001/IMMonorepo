import IMCore
import IMClientKit
import OSLog
import SwiftUI
import UIKit

struct SignedInRootView: View {
    @Environment(\.scenePhase) private var scenePhase
    private struct InvitationPresentationKey: Equatable {
        let url: URL?
        let isActive: Bool
    }
    private enum PresentedSettingsSheet: String, Identifiable {
        case accountSecurity
        case privacy
        case publicIdentity
        case deviceSessions
        case favorites

        var id: String { rawValue }
    }

    let appStore: AppStore
    let conversationStore: ConversationListStore
    let contactsStore: ContactsStore
    let privacySettingsStore: PrivacySettingsStore
    let userBlockSettingsStore: UserBlockSettingsStore?
    let publicIdentitySettingsStore: PublicIdentitySettingsStore?
    let pushWakeSettingsStore: PushWakeSettingsStore?
    let deviceSessionsStore: DeviceSessionsStore?
    let groupInvitationStore: GroupInvitationStore?
    @Binding var pendingGroupInvitationURL: URL?
    let localE2EConversationLaunchFixture: LiveLocalAccountE2EConversationLaunchFixture?
    let passwordLifecycleClient: PasswordLifecycleClient?
    let signOut: @MainActor @Sendable () async -> Void
    @State private var signOutTask: Task<Void, Never>?
    @State private var presentedSettingsSheet: PresentedSettingsSheet?
    @State private var rootNavigation = RootNavigationStore()
    @State private var signedInProfilePageID = UUID()

    var body: some View {
        @Bindable var rootNavigation = rootNavigation
        NavigationStack(path: $rootNavigation.path) {
        TabView(selection: $rootNavigation.selectedTab) {
            ConversationListView(
                store: conversationStore,
                localE2EConversationLaunchFixture: localE2EConversationLaunchFixture,
                rootNavigation: rootNavigation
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
                openPublicIdentity: { presentedSettingsSheet = .publicIdentity },
                openDevices: { presentedSettingsSheet = .deviceSessions },
                openPrivacy: { presentedSettingsSheet = .privacy },
                openSecurity: { presentedSettingsSheet = .accountSecurity },
                openFavorites: { presentedSettingsSheet = .favorites },
                signOut: {
                    guard signOutTask == nil else { return }
                    signOutTask = Task {
                        await signOut()
                        guard !Task.isCancelled else { return }
                        signOutTask = nil
                    }
                }
            )
            .task { await publicIdentitySettingsStore?.load() }
            .tabItem { Label("我的", systemImage: "person.crop.circle") }
            .tag(RootNavigationStore.Tab.account)

        }
            .navigationTitle(rootNavigation.selectedTab == .conversations ? (conversationStore.isShowingArchived ? "隐藏的聊天" : "消息") : rootNavigation.selectedTab == .contacts ? "联系人" : "我的")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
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
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                    Section("发起聊天") {
                    Button("新建群聊", systemImage: "person.2") {
                        rootNavigation.conversationAction = .newGroup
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
                            rootNavigation.conversationAction = .search
                        }
                        .accessibilityIdentifier("im.message.search")
                        Button("收藏", systemImage: "star") {
                            rootNavigation.conversationAction = .favorites
                        }
                        .accessibilityIdentifier("im.message.favorites")
                    }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("会话工具")
                    .accessibilityHint("打开隐藏的聊天、搜索和收藏")
                    .accessibilityIdentifier("im.conversation.tools")
                    Button("新建私聊", systemImage: "square.and.pencil") {
                        rootNavigation.conversationAction = .newDirect
                    }
                    .accessibilityIdentifier("im.conversation.new-direct")

                }
                } else if rootNavigation.selectedTab == .contacts {
                    ToolbarItem(placement: .topBarTrailing) {
                        NavigationLink(value: ContactsRoute.addFriend) {
                            Label("添加好友", systemImage: "person.badge.plus")
                        }.accessibilityIdentifier("im.contacts.add")
                    }
                }
            }
            .navigationDestination(for: ConversationRoute.self) { route in
                ConversationDetailView(
                    store: conversationStore.detailStore(for: route.roomID,
                        initialDraft: rootNavigation.fixtureRoomID == route.roomID ? localE2EConversationLaunchFixture?.initialMessage : nil,
                        initialMentionHandles: rootNavigation.fixtureRoomID == route.roomID ? localE2EConversationLaunchFixture?.initialMentionHandles : nil),
                    initiallyFocusedMessageID: route.messageID,
                    groupInvitationStore: groupInvitationStore)
            }
            .navigationDestination(for: LocalDirectConversationRoute.self) { route in
                if let service = conversationStore.localDirectConversationService {
                    LocalDirectConversationView(
                        store: conversationStore.localDirectConversationStore(
                            operationID: route.operationID, service: service),
                        conversations: conversationStore,
                        groupInvitations: groupInvitationStore)
                }
            }
            .navigationDestination(for: ContactsRoute.self) { route in
                switch route {
                case .groups:
                    GroupDirectoryView(store: conversationStore.makeGroupDirectoryStore(), conversations: conversationStore,
                        navigation: rootNavigation, invitations: groupInvitationStore)
                case .requests: FriendRequestsView(store: contactsStore)
                case .addFriend: AddFriendView(store: contactsStore)
                case .contact(let userID):
                    if let user = try? UserID(userID) {
                        UserProfileSheet(key: .init(userID: user, context: .relationship), usesNavigationStack: false)
                    }
                }
            }
            .task(id: InvitationPresentationKey(url: pendingGroupInvitationURL, isActive: scenePhase == .active)) {
                guard scenePhase == .active,
                      let url = pendingGroupInvitationURL, let invitations = groupInvitationStore else { return }
                // The signed-in presentation owns this work. Cold-start URLs
                // remain pending until its shared invitation sheet host is mounted.
                rootNavigation.selectedTab = .conversations
                Logger(subsystem: "com.stskcxfz.imapp", category: "GroupInvitationRouting")
                    .info("Opening pending invitation on active signed-in presentation")
                await invitations.open(url.absoluteString)
                Logger(subsystem: "com.stskcxfz.imapp", category: "GroupInvitationRouting")
                    .info("Invitation preview returned; cancelled: \(Task.isCancelled, privacy: .public), presenting: \(invitations.isPresentingJoin, privacy: .public)")
                guard !Task.isCancelled, pendingGroupInvitationURL == url else { return }
                pendingGroupInvitationURL = nil
            }
            .environment(\.resourceNavigation, rootNavigation)
            .onDisappear { signOutTask?.cancel() }
            .sheet(item: $presentedSettingsSheet) { sheet in
                switch sheet {
                case .favorites:
                    FavoriteMessagesSheet(store: conversationStore)
                case .accountSecurity:
                    if let passwordLifecycleClient {
                        NavigationStack { AccountSecurityView(client: passwordLifecycleClient, passwordChanged: signOut) }
                    }
                case .privacy:
                    NavigationStack {
                        PrivacySettingsView(
                            store: privacySettingsStore,
                            pushWakeSettingsStore: pushWakeSettingsStore,
                            userBlockSettingsStore: userBlockSettingsStore
                        )
                            .toolbar {
                                ToolbarItem(placement: .confirmationAction) {
                                    Button("完成") { presentedSettingsSheet = nil }
                                        .accessibilityIdentifier("im.privacy.done")
                                }
                            }
                    }
                case .publicIdentity:
                    if let publicIdentitySettingsStore {
                        NavigationStack {
                            PublicIdentitySettingsView(store: publicIdentitySettingsStore)
                                .toolbar {
                                    ToolbarItem(placement: .confirmationAction) {
                                        Button("完成") { presentedSettingsSheet = nil }
                                            .accessibilityIdentifier("im.identity.done")
                                    }
                                }
                        }
                    }
                case .deviceSessions:
                    if let deviceSessionsStore {
                        NavigationStack {
                            DeviceSessionsView(
                                store: deviceSessionsStore,
                                exitConfirmation: appStore.deviceRevocationPresentation,
                                retryExitConfirmation: { await appStore.retryDeviceRevocation() }
                            )
                                .toolbar {
                                    ToolbarItem(placement: .confirmationAction) {
                                        Button("完成") { presentedSettingsSheet = nil }
                                            .accessibilityIdentifier("im.device-sessions.done")
                                    }
                                }
                        }
                    }
                }
            }
        }
        .sheet(isPresented: Binding(
            get: { groupInvitationStore?.isPresentingJoin == true },
            set: { if !$0 { groupInvitationStore?.dismissJoin() } }
        )) {
            if let groupInvitationStore { GroupJoinSheet(store: groupInvitationStore) }
        }
        .task { await conversationStore.observeGroupCreation() }
        .authorPresentationPage(context: .list(signedInProfilePageID))
        .environment(\.resourceNavigation, rootNavigation)
        .environment(\.userInteractionContext, .init(contacts: contactsStore, conversations: conversationStore, navigation: rootNavigation))
    }
}
