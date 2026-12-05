import IMCore
import IMClientKit
import OSLog
import SwiftUI
import UIKit

struct RootView: View {
    @Environment(\.scenePhase) private var scenePhase
    private let configuration: AppLaunchConfiguration
    private let store: AppStore
    @State private var protectedDataRetryTask: Task<Void, Never>?
    @State private var pendingGroupInvitationURL: URL?
    @State private var showsPreviousSignOut = false
    #if DEBUG
    @State private var revocationVisualFixture: DeviceRevocationPresentation?
    #endif

    init(configuration: AppLaunchConfiguration, store: AppStore) {
        self.configuration = configuration
        self.store = store
        #if DEBUG
        _revocationVisualFixture = State(initialValue: configuration.showsPausedRevocation ? .paused : nil)
        #endif
    }

    var body: some View {
        #if DEBUG
        if configuration.revocationVisualAccessibility {
            rootContent
                .environment(\.dynamicTypeSize, .accessibility5)
                .environment(\.layoutDirection, .rightToLeft)
        } else {
            rootContent
        }
        #else
        rootContent
        #endif
    }

    @ViewBuilder private var rootContent: some View {
        ZStack {
            Group {
                switch store.route {
                case .launching:
                    // Keep the native launch background until local account data
                    // is ready; authentication recovery never becomes a page.
                    Color(uiColor: .systemBackground).ignoresSafeArea()
                        .accessibilityIdentifier("im.launch.local-bootstrap")
                case .signedOut, .authenticating:
                    signedOutContent
                        .disabled(store.route == .authenticating)
                case .localReadOnly:
                    if store.offlineStartupPresentation == .restoringSession {
                        ProgressView("正在恢复 会话…")
                    } else if let presentation = store.offlinePresentation {
                        OfflineRootView(presentation: presentation,
                            retryOnline: { await store.retryOnlineFromLocalReadOnly() }, signOut: { store.requestSignOut() })
                    } else { ProgressView("正在打开本地内容…") }
                case .signedIn:
                    if let conversationStore = store.conversationStore,
                       let contactsStore = store.contactsStore,
                       let privacySettingsStore = store.privacySettingsStore {
                        SignedInRootView(
                            appStore: store,
                            conversationStore: conversationStore,
                            contactsStore: contactsStore,
                            privacySettingsStore: privacySettingsStore,
                            userBlockSettingsStore: store.userBlockSettingsStore,
                            publicIdentitySettingsStore: store.publicIdentitySettingsStore,
                            pushWakeSettingsStore: store.pushWakeSettingsStore,
                            deviceSessionsStore: store.deviceSessionsStore,
                            groupInvitationStore: store.groupInvitationStore,
                            pendingGroupInvitationURL: $pendingGroupInvitationURL,
                            localE2EConversationLaunchFixture: configuration.localE2EConversationLaunchFixture,
                            passwordLifecycleClient: store.passwordLifecycleClient(),
                            signOut: { store.requestSignOut() }
                        )
                        .environment(\.mediaThumbnailCache, store.mediaThumbnailCache)
                        .environment(\.avatarPipeline, store.avatarPipeline)
                    } else {
                        ProgressView("正在打开本地会话…")
                    }
                case .uiTestingLiveLocalAccountCleanupCompleted:
                    Text("本地 E2E 测试数据已清理")
                        .accessibilityIdentifier("im.local-e2e.cleanup.completed")
                case .protectedDataUnavailable:
                    VStack(spacing: 16) {
                        ContentUnavailableView(
                            "受保护凭据暂不可用",
                            systemImage: "lock.trianglebadge.exclamationmark",
                            description: Text("请解锁设备后重试。")
                        )
                        Button("重试") {
                            protectedDataRetryTask?.cancel()
                            protectedDataRetryTask = Task { await store.retryProtectedDataAccess() }
                        }
                        .accessibilityIdentifier("im.protected-data.retry")
                    }
                case .signOutPendingCredentialDeletion:
                    VStack(spacing: 16) {
                        ContentUnavailableView(
                            "正在完成退出登录",
                            systemImage: "lock.trianglebadge.exclamationmark",
                            description: Text("请解锁设备后重试，以保存退出任务并删除本机登录凭据。")
                        )
                        Button("重试") {
                            protectedDataRetryTask?.cancel()
                            protectedDataRetryTask = Task { await store.retryPendingCredentialDeletion() }
                        }
                        .accessibilityIdentifier("im.sign-out.pending.retry")
                    }
                case .unavailable(let message):
                    ContentUnavailableView("暂不可用", systemImage: "exclamationmark.triangle", description: Text(message))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemGroupedBackground))
        .onDisappear { protectedDataRetryTask?.cancel() }
        .task { await store.restore() }
        .task(id: scenePhase) {
            switch scenePhase {
            case .active:
                await store.applicationDidBecomeActive()
            case .background:
                await store.applicationDidEnterBackground()
            case .inactive:
                break
            @unknown default:
                break
            }
        }
        .onOpenURL { url in
            guard url.scheme?.lowercased() == "iim", url.host == "group-invite" else { return }
            Logger(subsystem: "com.stskcxfz.imapp", category: "GroupInvitationRouting")
                .info("Invitation URL received; scene active: \(scenePhase == .active, privacy: .public)")
            pendingGroupInvitationURL = url
        }
    }

    @ViewBuilder private var signedOutContent: some View {
        #if DEBUG
        if let scope = configuration.resourceCenterTestScope {
            ResourceCenterUITestView(scope: scope,
                cleanup: configuration.resourceCenterTestCleanup)
        } else if let scope = configuration.mediaFileTestScope {
            MediaFileUsageUITestView(scope: scope,
                cleanup: configuration.mediaFileTestCleanup)
        } else if let scope = configuration.groupAvatarRecoveryTestScope {
            GroupAvatarRecoveryUITestView(scope: scope,
                cleanup: configuration.groupAvatarRecoveryTestCleanup)
        } else { signInContent }
        #else
        signInContent
        #endif
    }

    private var signInContent: some View {
        NavigationStack {
            SignInView(store: store, authenticationMessage: store.authenticationMessage,
                initialPasswordMode: configuration.initialPasswordMode, initialAccountHandle: configuration.initialLocalE2ETestAccountHandle,
                initialPassword: configuration.initialLocalE2ETestPassword, initialPublicHandle: configuration.initialLocalE2ETestPublicHandle,
                initialDisplayName: configuration.initialLocalE2ETestDisplayName)
                .toolbar {
                    if revocationPresentation != .hidden {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("上次退出") { showsPreviousSignOut = true }
                                .accessibilityIdentifier("im.revocation.open")
                        }
                    }
                }
        }
        .sheet(isPresented: $showsPreviousSignOut) {
            NavigationStack {
                ScrollView {
                    if revocationPresentation == .hidden {
                        Text("此前的退出任务已处理。")
                    } else {
                        DeviceRevocationStatusView(state: revocationPresentation) {
                            #if DEBUG
                            if revocationVisualFixture != nil { revocationVisualFixture = .pending; return }
                            #endif
                            await store.retryDeviceRevocation()
                        }
                    }
                }
                .padding()
                .navigationTitle("上次退出")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { showsPreviousSignOut = false }
                            .accessibilityIdentifier("im.revocation.close")
                    }
                }
            }
        }
    }

    private var revocationPresentation: DeviceRevocationPresentation {
        #if DEBUG
        if let revocationVisualFixture { return revocationVisualFixture }
        #endif
        return store.deviceRevocationPresentation
    }
}

struct SignInView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Bindable var store: AppStore
    let authenticationMessage: String?
    @State private var accountHandle = ""
    @State private var password = ""
    @State private var publicHandle = ""
    @State private var displayName = ""
    @State private var mode: AppStore.PasswordMode = .signIn
    @State private var inputValidationMessage: String?
    @State private var actionTask: Task<Void, Never>?
    @State private var securityPresented = false

    init(
        store: AppStore,
        authenticationMessage: String?,
        initialPasswordMode: AppStore.PasswordMode = .signIn,
        initialAccountHandle: String? = nil,
        initialPassword: String? = nil,
        initialPublicHandle: String? = nil,
        initialDisplayName: String? = nil
    ) {
        self.store = store
        self.authenticationMessage = authenticationMessage
        _mode = State(initialValue: initialPasswordMode)
        _accountHandle = State(initialValue: initialAccountHandle ?? "")
        _password = State(initialValue: initialPassword ?? "")
        _publicHandle = State(initialValue: initialPublicHandle ?? "")
        _displayName = State(initialValue: initialDisplayName ?? "")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: dynamicTypeSize.isAccessibilitySize ? 12 : 24) {
                if !dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 16) {
                        Image(systemName: "bubble.left.and.bubble.right.fill")
                            .font(.system(size: 32, weight: .semibold))
                            .foregroundStyle(VisualStyle.accent)
                            .frame(width: 72, height: 72)
                            .background(VisualStyle.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 24))
                            .accessibilityHidden(true)
                        Text(mode == .register ? "开启新的交流" : "欢迎回来")
                            .font(.largeTitle.weight(.bold))
                            .accessibilityAddTraits(.isHeader)
                        Text(mode == .register ? "创建账号，与朋友保持联系。" : "让每一次交流，更近一点。")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }.padding(.top, 24).padding(.bottom, 8)
                }
                VStack {
                    Picker("操作", selection: $mode) {
                        Text("登录").tag(AppStore.PasswordMode.signIn)
                        Text("注册").tag(AppStore.PasswordMode.register)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("im.password.mode")
                }
                if let feedbackMessage {
                    VStack {
                        Text(feedbackMessage)
                            .font(.body)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("im.authentication.message")
                    }
                }
                VStack(alignment: .leading, spacing: 12) {
                    Text("账号信息").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    TextField("账号", text: $accountHandle)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("im.password.account-handle")
                        .inputSurface()
                    SecureField("密码", text: $password)
                        .textContentType(mode == .register ? .newPassword : .password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("im.password.value")
                        .inputSurface()
                    if mode == .register {
                        TextField("公开 ID", text: $publicHandle)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityHint("例如 @alice")
                            .accessibilityIdentifier("im.identity.public-handle")
                            .inputSurface()
                        TextField("显示名称", text: $displayName)
                            .accessibilityIdentifier("im.identity.display-name")
                            .inputSurface()
                        Text("请妥善保存密码。注册后可在“我的 → 账号安全”设置离线恢复码；密码和恢复码都丢失后，将无法找回账号。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Button {
                        guard canSubmitPasswordAction else {
                            inputValidationMessage = validationMessage
                            return
                        }

                        inputValidationMessage = nil
                        let submittedPassword = password
                        password = ""
                        run { [accountHandle, mode, publicHandle, displayName] in
                            await store.authenticatePassword(
                                accountHandle: accountHandle,
                                password: submittedPassword,
                                mode: mode,
                                publicHandle: publicHandle,
                                displayName: displayName
                            )
                        }
                    } label: {
                        if store.route == .authenticating {
                            ProgressView("正在验证身份…")
                        } else {
                            Text(mode == .register ? "注册" : "登录")
                        }
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    .controlSize(.large)
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("im.password.submit")
                }

                VStack {
                    Button { securityPresented = true } label: {
                        Text("找回账号与账号安全")
                            .font(.subheadline)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("im.security.open")
                }
            }.padding(dynamicTypeSize.isAccessibilitySize ? 16 : 24).frame(maxWidth: 480).frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .pageSurface()
        .navigationTitle(mode == .register ? "注册" : "登录")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $securityPresented) {
            if let client = store.passwordLifecycleClient() {
                NavigationStack { AccountSecurityView(client: client, initialAction: .recover) }
            }
        }
        .onAppear {
            if let feedbackMessage {
                announceAccessibilityAnnouncement(feedbackMessage)
            }
        }
        .onChange(of: feedbackMessage) { _, updatedMessage in
            if let updatedMessage {
                announceAccessibilityAnnouncement(updatedMessage)
            }
        }
    }

    private var canSubmitPasswordAction: Bool {
        !accountHandle.isEmpty
            && !password.isEmpty
            && (mode == .signIn || (!publicHandle.isEmpty && !displayName.isEmpty))
    }

    private var validationMessage: String {
        mode == .register
            ? "请输入账号、密码、公开 ID 和显示名称。"
            : "请输入账号和密码。"
    }

    private var feedbackMessage: String? {
        authenticationMessage ?? inputValidationMessage
    }

    private func run(_ operation: @escaping @MainActor @Sendable () async -> Void) {
        actionTask?.cancel()
        actionTask = Task { await operation() }
    }
}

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
                        ConnectionStatusButton(store: appStore, navigationTitle:
                            conversationStore.isShowingArchived ? "隐藏的聊天" : "消息")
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
                    LocalDirectConversationView(operationID: route.operationID,
                        service: service, conversations: conversationStore,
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
