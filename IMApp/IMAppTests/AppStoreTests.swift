import Testing
@testable import IMApp

@MainActor
struct AppStoreTests {
    @Test("实时启动任务结束后允许新的前台尝试")
    func completedRealtimeAttemptReleasesTheGate() {
        var gate = RealtimeAttemptGate()

        let first = gate.begin(ifApplicationActive: true)
        #expect(first != nil)
        guard let first else { return }
        #expect(gate.hasInFlightAttempt)
        let concurrentAttempt = gate.begin(ifApplicationActive: true)
        #expect(concurrentAttempt == nil)

        let released = gate.finish(generation: first)
        #expect(released)
        #expect(!gate.hasInFlightAttempt)
        let second = gate.begin(ifApplicationActive: true)
        #expect(second != nil)
        guard let second else { return }
        #expect(second > first)
    }

    @Test("已取消实时启动的迟到完成不能释放新任务")
    func staleRealtimeAttemptCompletionCannotReleaseNewAttempt() {
        var gate = RealtimeAttemptGate()

        let first = gate.begin(ifApplicationActive: true)
        #expect(first != nil)
        guard let first else { return }
        gate.cancel()
        let second = gate.begin(ifApplicationActive: true)
        #expect(second != nil)
        guard let second else { return }

        let staleCompletionWasIgnored = !gate.finish(generation: first)
        #expect(staleCompletionWasIgnored)
        #expect(gate.hasInFlightAttempt)
        #expect(gate.matchesCurrentGeneration(second))
        let currentCompletionReleasedGate = gate.finish(generation: second)
        #expect(currentCompletionReleasedGate)
    }

    @Test("旧登录尝试不能覆盖新的认证流程")
    func staleAuthenticationAttemptCannotOwnTheCurrentRoute() {
        var gate = AuthenticationAttemptGate()

        let first = gate.begin()
        let second = gate.begin()

        #expect(second > first)
        #expect(!gate.matchesCurrentGeneration(first))
        #expect(gate.matchesCurrentGeneration(second))
    }

    @Test("退出登录只允许一个端点删除与凭据清理流程")
    func signOutIsSingleFlight() {
        var gate = SignOutAttemptGate()

        let first = gate.begin()
        let duplicate = gate.begin()
        #expect(first)
        #expect(!duplicate)
        #expect(gate.isInFlight)

        gate.finish()
        #expect(!gate.isInFlight)
        let afterFinish = gate.begin()
        #expect(afterFinish)
    }

    @Test("UI test startup mode bypasses device state and remains signed out")
    func uiTestingStartupModeStaysSignedOut() async {
        let store = AppStore(startupMode: .uiTestingSignedOut)

        await store.restore()

        #expect(store.route == .signedOut)
        #expect(store.authenticationMessage == nil)
    }

    @Test("本地账号 UI 集成模式仅在显式恢复模式读取同一测试存储域")
    func uiTestingLiveLocalAccountModeDoesNotRestorePersistedSession() {
        #expect(AppStore.StartupMode.production.restoresPersistedSession)
        #expect(!AppStore.StartupMode.uiTestingSignedOut.restoresPersistedSession)
        #expect(!AppStore.StartupMode.uiTestingLiveLocalAccount.restoresPersistedSession)
        #expect(AppStore.StartupMode.uiTestingLiveLocalAccountRestore.restoresPersistedSession)
        #expect(!AppStore.StartupMode.uiTestingLiveLocalAccountCleanup.restoresPersistedSession)
        #expect(AppStore.StartupMode.uiTestingLiveLocalAccount.needsRuntimeConfiguration)
        #expect(AppStore.StartupMode.uiTestingLiveLocalAccountRestore.needsRuntimeConfiguration)
        #expect(AppStore.StartupMode.uiTestingLiveLocalAccountCleanup.needsRuntimeConfiguration)
        #expect(!AppStore.StartupMode.uiTestingSignedOut.needsRuntimeConfiguration)
        #expect(AppStore.StartupMode.uiTestingLiveLocalAccount.usesLiveLocalAccountE2ETestScope)
        #expect(AppStore.StartupMode.uiTestingLiveLocalAccountRestore.usesLiveLocalAccountE2ETestScope)
        #expect(AppStore.StartupMode.uiTestingLiveLocalAccountCleanup.usesLiveLocalAccountE2ETestScope)
        #expect(!AppStore.StartupMode.production.usesLiveLocalAccountE2ETestScope)
    }
}
