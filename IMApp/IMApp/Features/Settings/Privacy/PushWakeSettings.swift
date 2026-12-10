import Foundation
import IMClientKit
import Observation
import UIKit

/// 推送开关偏好的存储能力。
///
/// 用户偏好会在账号缓存退役后继续保留；远端意图与确认仍以 SQLite 为权威。
/// 只有当前活动存储接受了持久化快照之后，才会在主线程上写入界面状态。
@MainActor
protocol PushWakePreferenceStoring: AnyObject {
    /// 查询推送开关偏好。
    ///
    /// - Returns: 当前是否开启推送。
    func isEnabled() -> Bool

    /// 设置推送开关偏好。
    ///
    /// - Parameter enabled: 目标开关状态。
    func setEnabled(_ enabled: Bool)
}

/// 基于 `UserDefaults` 的推送开关偏好存储。
@MainActor
final class UserDefaultsPushWakePreferenceStore: PushWakePreferenceStoring {
    private let defaults: UserDefaults
    private let key: String
    /// 以偏好存储与键名构造。
    ///
    /// - Parameters:
    ///   - defaults: 偏好存储，默认标准存储。
    ///   - key: 偏好键。
    init(defaults: UserDefaults = .standard, key: String) { self.defaults = defaults; self.key = key }
    func isEnabled() -> Bool { defaults.bool(forKey: key) }
    func setEnabled(_ enabled: Bool) { defaults.set(enabled, forKey: key) }
}

/// 远程通知注册能力。
///
/// UIKit 的注册请求是主线程副作用；其回调由 `AppDelegate` 持有，
/// 后者只把不透明令牌转交给当前活动的设置存储。
@MainActor
protocol RemoteNotificationRegistering: AnyObject {
    /// 向系统发起远程通知注册。
    func registerForRemoteNotifications()
}

/// 本地可见通知权限请求能力。
@MainActor
protocol UserNotificationAuthorizing: AnyObject {
    /// 请求系统通知横幅、声音与角标权限。
    ///
    /// - Returns: 用户或系统当前是否允许通知展示。
    func requestAlertAuthorization() async -> Bool
}

/// 推送设备令牌接收能力。
@MainActor
protocol PushDeviceTokenReceiving: AnyObject {
    /// 接收系统下发的 APNs 令牌。
    ///
    /// - Parameter token: 不透明设备令牌。
    func receiveAPNSToken(_ token: String) async

    /// 处理远程通知注册失败。
    func remoteNotificationRegistrationFailed() async
}

/// 后台推送处理能力。
///
/// 后台推送只是「请运行已认证同步路径」的有损请求，
/// 它本身既不会包含聊天消息，也不会确认聊天消息。
@MainActor
protocol PushWakeHandling: AnyObject {
    /// 处理一次后台推送唤醒。
    ///
    /// - Returns: 后台抓取结果。
    func handlePushWake() async -> UIBackgroundFetchResult
}

/// 推送唤醒设置错误。
enum PushWakeSettingsError: Error { case endpointRemovalPending }

@MainActor
@Observable
final class PushWakeSettingsStore {
    enum State: Equatable { case loading, disabled, waitingForToken, registering, enabled, retryableFailure }
    private let reconciler: PushIntentReconciler
    private let preferences: any PushWakePreferenceStoring
    private weak var remoteNotificationRegistrar: (any RemoteNotificationRegistering)?
    private weak var notificationAuthorizer: (any UserNotificationAuthorizing)?
    private let environment: ClientPushEndpointEnvironment
    private(set) var state: State = .loading
    private(set) var isEnabled = false
    private(set) var bannerPermissionDenied = false
    private(set) var feedback: String?
    private(set) var isSigningOut = false
    private var stopped = false
    private var lifecycle = UUID()
    private var inputID: UUID?
    private var tokenFailed = false
    private var lastSnapshot: LocalPushIntent?
    private var runner: Task<Void, Never>?
    private var observer: Task<Void, Never>?
    private var authorizationTask: Task<Void, Never>?
    private var stopTask: Task<Void, Never>?

    init(
        reconciler: PushIntentReconciler,
        preferences: any PushWakePreferenceStoring,
        remoteNotificationRegistrar: any RemoteNotificationRegistering,
        notificationAuthorizer: (any UserNotificationAuthorizing)? = nil,
        environment: ClientPushEndpointEnvironment
    ) {
        self.reconciler = reconciler
        self.preferences = preferences
        self.remoteNotificationRegistrar = remoteNotificationRegistrar
        self.notificationAuthorizer = notificationAuthorizer ?? (remoteNotificationRegistrar as? any UserNotificationAuthorizing)
        self.environment = environment
    }

    isolated deinit {
        runner?.cancel()
        observer?.cancel()
        authorizationTask?.cancel()
    }

    func activate() async {
        guard !stopped, observer == nil else { return }
        let id = lifecycle
        do {
            let value = try await reconciler.state()
            guard id == lifecycle, !Task.isCancelled else { return }
            apply(value)
            observer = Task { [weak self, reconciler] in
                do {
                    for try await value in reconciler.updates() {
                        guard let self, self.lifecycle == id, !Task.isCancelled else { return }
                        if self.inputID == nil { self.apply(value) }
                    }
                } catch {
                    guard let self, self.lifecycle == id, !Task.isCancelled else { return }
                    self.fail("暂时无法读取后台同步唤醒设置，请重试。")
                }
            }
            startRunner()
            if value.desiredEnabled { requestFreshToken() }
        } catch { if id == lifecycle { fail("暂时无法读取后台同步唤醒设置，请重试。") } }
    }

    func setEnabled(_ enabled: Bool) async {
        guard !stopped, !isSigningOut, !Task.isCancelled else { return }
        let id = UUID(); inputID = id
        isEnabled = enabled; state = .registering; feedback = nil; tokenFailed = false
        if !enabled {
            authorizationTask?.cancel()
            authorizationTask = nil
            bannerPermissionDenied = false
        }
        do {
            try await reconciler.setEnabled(enabled)
            let value = try await reconciler.state()
            guard inputID == id, !stopped else { return }
            inputID = nil; apply(value)
            if value.desiredEnabled && value.waitingForToken { requestFreshToken() }
        } catch {
            guard inputID == id, !stopped else { return }
            let saved = try? await reconciler.state()
            guard inputID == id, !stopped else { return }
            inputID = nil
            if let saved { apply(saved) }
            if saved?.preferenceEnabled != enabled { fail("设置尚未保存，请重试。") }
        }
    }

    func receiveAPNSToken(_ token: String) async {
        guard !stopped, !isSigningOut, isEnabled else { return }
        let id = lifecycle
        tokenFailed = false
        do {
            try await reconciler.receiveToken(provider: .apns, environment: environment, value: token)
            let value = try await reconciler.state()
            guard id == lifecycle, inputID == nil else { return }
            apply(value)
        } catch {
            guard id == lifecycle, isEnabled, inputID == nil else { return }
            fail("后台同步唤醒注册尚未完成，请重试。")
        }
    }

    func remoteNotificationRegistrationFailed() async {
        guard !stopped, !isSigningOut, isEnabled else { return }
        let id = lifecycle
        do {
            let current = try await reconciler.state()
            guard id == lifecycle, isEnabled, !isSigningOut, current.waitingForToken, inputID == nil,
                  current.revision >= (lastSnapshot?.revision ?? 0) else { return }
            tokenFailed = true
            fail("此设备暂无法获取后台同步唤醒令牌，请稍后重试。")
        } catch { if id == lifecycle { fail("暂时无法读取后台同步唤醒设置，请重试。") } }
    }

    func retry() async {
        guard !stopped, !isSigningOut, inputID == nil else { return }
        let id = lifecycle
        do {
            try await reconciler.setEnabled(isEnabled)
            let value = try await reconciler.state()
            if value.pauseReason != nil { try await reconciler.restartSession() }
            guard id == lifecycle else { return }
            tokenFailed = false
            startRunner()
            let current = try await reconciler.state()
            guard id == lifecycle else { return }
            apply(current)
            if current.desiredEnabled && current.waitingForToken { requestFreshToken() }
        } catch { if id == lifecycle { fail("暂时无法重试后台同步唤醒设置。") } }
    }

    func deactivateForSignOut() async throws {
        guard !stopped else { throw CancellationError() }
        isSigningOut = true; inputID = nil; isEnabled = false; state = .registering; feedback = nil
        do {
            try await Self.removeEndpoint(using: reconciler)
            state = .disabled
        } catch {
            fail("后台同步唤醒端点尚未移除，请联网后重试退出登录。")
            throw error
        }
    }

    static func removeEndpoint(using reconciler: PushIntentReconciler) async throws {
        try await reconciler.prepareSignOut()
        // One epoch read, one claim, one publish, plus a superseded old flight.
        for _ in 0..<4 {
            try Task.checkCancellation()
            let current = try await reconciler.state()
            if !current.desiredEnabled && !current.pending { return }
            let result = try await reconciler.flushOnce()
            if result == .retryScheduled || result == .paused || result == .idle { break }
        }
        let current = try await reconciler.state()
        guard !current.desiredEnabled, !current.pending else { throw PushWakeSettingsError.endpointRemovalPending }
    }

    func stop() async {
        if let stopTask { await stopTask.value; return }
        stopped = true; lifecycle = UUID(); inputID = nil
        let run = runner, observe = observer, auth = authorizationTask
        runner = nil; observer = nil; authorizationTask = nil
        run?.cancel(); observe?.cancel(); auth?.cancel()
        let task = Task { [reconciler] in
            await reconciler.stop()
            await run?.value; await observe?.value; await auth?.value
        }
        stopTask = task
        await task.value
    }

    private func startRunner() {
        guard runner == nil, !stopped else { return }
        let id = lifecycle
        runner = Task { [weak self, reconciler] in
            do { try await reconciler.run() }
            catch is CancellationError { }
            catch {
                guard let self, self.lifecycle == id else { return }
                self.fail("后台同步唤醒暂时无法同步，请重试。")
            }
            guard let self, self.lifecycle == id else { return }
            self.runner = nil
        }
    }

    private func apply(_ value: LocalPushIntent) {
        if let prior = lastSnapshot {
            guard value.ownerID == prior.ownerID, value.revision >= prior.revision else { return }
            if value.revision == prior.revision {
                guard (value.epoch ?? 0) >= (prior.epoch ?? 0) else { return }
                if value.epoch == prior.epoch {
                    guard value.acknowledgedRevision >= prior.acknowledgedRevision else { return }
                    if value.acknowledgedRevision == prior.acknowledgedRevision {
                        guard value.attemptCount >= prior.attemptCount else { return }
                        if prior.pauseReason != nil && value.pauseReason == nil { return }
                    }
                }
            }
        }
        lastSnapshot = value
        preferences.setEnabled(value.preferenceEnabled)
        if isSigningOut && value.desiredEnabled { return }
        isEnabled = isSigningOut ? false : value.preferenceEnabled
        feedback = nil
        if value.pauseReason != nil { fail("后台同步唤醒设置已暂停，请重试。") }
        else if value.attemptCount > 0 && value.pending { fail("设置尚未同步，将自动重试。") }
        else if value.waitingForToken {
            if tokenFailed { fail("此设备暂无法获取后台同步唤醒令牌，请稍后重试。") }
            else { state = .waitingForToken }
        } else if value.pending { state = .registering }
        else { state = value.desiredEnabled ? .enabled : .disabled }
    }

    private func requestFreshToken() {
        guard isEnabled, !isSigningOut else { return }
        tokenFailed = false
        remoteNotificationRegistrar?.registerForRemoteNotifications()
        if let notificationAuthorizer {
            let id = lifecycle
            authorizationTask?.cancel()
            authorizationTask = Task { [weak self, weak notificationAuthorizer] in
                guard let notificationAuthorizer else { return }
                let granted = await notificationAuthorizer.requestAlertAuthorization()
                guard let self, !self.stopped, !self.isSigningOut, self.isEnabled, self.lifecycle == id, !Task.isCancelled else {
                    return
                }
                self.bannerPermissionDenied = !granted
            }
        }
    }
    private func fail(_ message: String) { state = .retryableFailure; feedback = message }
}
