import IMCore
import IMClientKit
import OSLog
import SwiftUI
import UIKit

struct RootView: View {
    @State private var revocationPath = NavigationPath()

    @State private var signInPath = NavigationPath()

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

    private var rootContent: some View {
        ZStack {
            if store.route.showsAccount {
                accountContent
            } else {
                signInEntry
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

    @ViewBuilder private var accountContent: some View {
        if case .localReadOnly = store.route {
            if store.offlineStartupPresentation == .restoringSession {
                ProgressView("正在恢复 会话…")
            } else if let presentation = store.offlinePresentation {
                OfflineRootView(
                    presentation: presentation,
                    retryOnline: { await store.retryOnlineFromLocalReadOnly() },
                    signOut: { store.requestSignOut() }
                )
            } else {
                ProgressView("正在打开本地内容…")
            }
        } else if let conversationStore = store.conversationStore,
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
            .environment(\.profileDirectory, store.profileDirectory)
            .environment(\.avatarImageStore, store.avatarStore)
        } else {
            ProgressView("正在打开本地会话…")
        }
    }

    @ViewBuilder private var signInEntry: some View {
        if let interruption = store.route.signInInterruption {
            signInStatus(interruption)
        } else {
            signedOutContent.disabled(store.route == .authenticating)
        }
    }

    @ViewBuilder private func signInStatus(_ interruption: AppStore.SignInInterruption) -> some View {
        switch interruption {
        case .launching:
            Color(uiColor: .systemBackground).ignoresSafeArea()
                .accessibilityIdentifier("im.launch.local-bootstrap")
        case .retry(let retry):
            accountAccessNotice(retry)
        case .unavailable(let message):
            ContentUnavailableView("暂不可用", systemImage: "exclamationmark.triangle", description: Text(message))
        case .testCleanupCompleted:
            Text("本地 E2E 测试数据已清理")
                .accessibilityIdentifier("im.local-e2e.cleanup.completed")
        }
    }

    private func accountAccessNotice(_ retry: AppStore.AccountAccessRetry) -> some View {
        let isSignOut = retry == .signOut
        return VStack(spacing: 16) {
            ContentUnavailableView(
                isSignOut ? "正在完成退出登录" : "受保护凭据暂不可用",
                systemImage: "lock.trianglebadge.exclamationmark",
                description: Text(isSignOut
                    ? "请解锁设备后重试，以保存退出任务并删除本机登录凭据。"
                    : "请解锁设备后重试。")
            )
            Button("重试") {
                protectedDataRetryTask?.cancel()
                protectedDataRetryTask = Task {
                    if isSignOut {
                        await store.retryPendingCredentialDeletion()
                    } else {
                        await store.retryProtectedDataAccess()
                    }
                }
            }
            .accessibilityIdentifier(isSignOut ? "im.sign-out.pending.retry" : "im.protected-data.retry")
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
        NavigationStack(path: $signInPath) {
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
            NavigationStack(path: $revocationPath) {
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
