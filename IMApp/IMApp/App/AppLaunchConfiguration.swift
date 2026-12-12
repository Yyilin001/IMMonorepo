import Foundation

@MainActor
struct AppLaunchConfiguration {
    let startupMode: AppStore.StartupMode
    let liveLocalAccountE2ETestScope: LiveLocalAccountE2ETestScope?
    let forcesUnavailableRealtime: Bool
    let initialPasswordMode: AppStore.PasswordMode
    let initialLocalE2ETestAccountHandle: String?
    let initialLocalE2ETestPassword: String?
    let initialLocalE2ETestPublicHandle: String?
    let initialLocalE2ETestDisplayName: String?
    let localE2EConversationLaunchFixture: LiveLocalAccountE2EConversationLaunchFixture?
    #if DEBUG
    let revocationVisualAccessibility: Bool
    let groupAvatarRecoveryTestScope: UUID?
    let mediaFileTestScope: UUID?
    let mediaFileTestCleanup: Bool
    let groupAvatarRecoveryTestCleanup: Bool
    let showsPausedRevocation: Bool
    enum PullSearchFixture: String { case empty, populated }
    let pullSearchFixture: PullSearchFixture?
    let showsChatMessageZoomFixture: Bool
    #endif

    init(startupMode override: AppStore.StartupMode? = nil, arguments: [String] = ProcessInfo.processInfo.arguments) {
        #if DEBUG
        let startupMode: AppStore.StartupMode
        if let override {
            startupMode = override
        } else if arguments.contains("ui-testing-live-local-account") {
            startupMode = arguments.contains("ui-testing-cleanup-local-account")
                ? .uiTestingLiveLocalAccountCleanup
                : arguments.contains("ui-testing-restore-local-account")
                    ? .uiTestingLiveLocalAccountRestore : .uiTestingLiveLocalAccount
        } else if arguments.contains("ui-testing-signed-out") {
            startupMode = .uiTestingSignedOut
        } else { startupMode = .production }
        self.startupMode = startupMode
        if startupMode.usesLiveLocalAccountE2ETestScope,
           let value = Self.launchArgumentValue(arguments, named: "ui-testing-e2e-scope") {
            liveLocalAccountE2ETestScope = .init(rawValue: value)
        } else { liveLocalAccountE2ETestScope = nil }
        forcesUnavailableRealtime = startupMode.usesLiveLocalAccountE2ETestScope && arguments.contains("ui-testing-unavailable-realtime")
        groupAvatarRecoveryTestScope = startupMode == .uiTestingSignedOut
            ? Self.launchArgumentValue(arguments, named: "ui-testing-resource-scope").flatMap(UUID.init(uuidString:)) : nil
        mediaFileTestScope = startupMode == .uiTestingSignedOut
            ? Self.launchArgumentValue(arguments, named: "ui-testing-media-scope").flatMap(UUID.init(uuidString:)) : nil
        revocationVisualAccessibility = startupMode == .uiTestingSignedOut && arguments.contains("ui-testing-revocation-accessibility")
        showsPausedRevocation = startupMode == .uiTestingSignedOut && arguments.contains("ui-testing-revocation-paused")
        pullSearchFixture = startupMode == .uiTestingSignedOut
            ? Self.launchArgumentValue(arguments, named: "ui-testing-pull-search").flatMap(PullSearchFixture.init(rawValue:)) : nil
        showsChatMessageZoomFixture = startupMode == .uiTestingSignedOut && arguments.contains("ui-testing-chat-message-zoom")
        initialPasswordMode = arguments.contains("ui-testing-password-register") ? .register : .signIn
        initialLocalE2ETestAccountHandle = startupMode == .uiTestingLiveLocalAccount
            ? Self.launchArgumentValue(arguments, named: "ui-testing-account-handle")
            : nil
        initialLocalE2ETestPassword = startupMode == .uiTestingLiveLocalAccount
            ? Self.launchArgumentValue(arguments, named: "ui-testing-local-password")
            : nil
        initialLocalE2ETestPublicHandle = startupMode == .uiTestingLiveLocalAccount
            ? Self.launchArgumentValue(arguments, named: "ui-testing-public-handle")
            : nil
        initialLocalE2ETestDisplayName = startupMode == .uiTestingLiveLocalAccount
            ? Self.launchArgumentValue(arguments, named: "ui-testing-display-name")
            : nil
        localE2EConversationLaunchFixture = startupMode.usesLiveLocalAccountE2ETestScope
            ? .init(
                directTargetHandle: Self.launchArgumentValue(arguments, named: "ui-testing-direct-target"),
                initialMessage: Self.launchArgumentValue(arguments, named: "ui-testing-message"),
                initialMentionHandles: Self.launchArgumentValue(arguments, named: "ui-testing-message-mentions"),
                initialGroupTitle: Self.launchArgumentValue(arguments, named: "ui-testing-group-title"),
                initialGroupMemberHandles: Self.launchArgumentValue(arguments, named: "ui-testing-group-members")
            )
            : nil
        mediaFileTestCleanup = arguments.contains("ui-testing-media-cleanup")
        groupAvatarRecoveryTestCleanup = arguments.contains("ui-testing-resource-cleanup")
        #else
        startupMode = .production
        liveLocalAccountE2ETestScope = nil
        forcesUnavailableRealtime = false
        initialPasswordMode = .signIn
        initialLocalE2ETestAccountHandle = nil
        initialLocalE2ETestPassword = nil
        initialLocalE2ETestPublicHandle = nil
        initialLocalE2ETestDisplayName = nil
        localE2EConversationLaunchFixture = nil
        #endif
    }

    #if DEBUG
    private static func launchArgumentValue(_ arguments: [String], named name: String) -> String? {
        guard let argumentIndex = arguments.firstIndex(of: name) else { return nil }
        let valueIndex = arguments.index(after: argumentIndex)
        return valueIndex < arguments.endIndex ? arguments[valueIndex] : nil
    }
    #endif
}

extension AppStore {
    /// 由应用委托在任何场景或回调之前构造应用存储。
    ///
    /// 调试期的启动隔离必须对界面启动与无界面启动保持一致，
    /// 因此启动模式与端到端测试作用域都由同一组启动参数推导。
    ///
    static func launched(configuration: AppLaunchConfiguration,
                         remoteNotificationRegistrar: any RemoteNotificationRegistering) -> AppStore {
        .init(startupMode: configuration.startupMode,
              liveLocalAccountE2ETestScope: configuration.liveLocalAccountE2ETestScope,
              debugForcesUnavailableRealtimeForLiveLocalAccountE2E: configuration.forcesUnavailableRealtime,
              remoteNotificationRegistrar: remoteNotificationRegistrar)
    }
}
