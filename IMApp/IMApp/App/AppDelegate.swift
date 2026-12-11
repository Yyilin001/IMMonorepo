import Foundation
import IMClientKit
import IMCore
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif
import UserNotifications

/// 远程通知注册能力。
///
/// UIKit 的注册请求是主线程副作用；其回调由 `AppDelegate` 持有并转发给当前活动账号状态所有者。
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

/// 通知横幅与点击路由接收协议。
@MainActor
protocol PushNotificationPresentationHandling: AnyObject {
    /// 判断当前前台状态下是否应展示该会话的系统通知横幅。
    func shouldPresentForegroundNotification(for roomID: RoomID?) -> Bool
    /// 响应用户点击系统通知，路由到对应会话。
    func openConversationFromNotification(roomID: RoomID, messageID: MessageID?)
}

/// 承载 `UIApplication` 与 `UNUserNotificationCenter` 回调边界的应用推送委托。
///
/// 它绝不记录 APNs 令牌或注册错误：两者都属于敏感端点材料。
#if canImport(UIKit)
typealias PlatformApplicationDelegate = UIApplicationDelegate
#elseif canImport(AppKit)
typealias PlatformApplicationDelegate = NSApplicationDelegate
#endif

@MainActor
final class AppDelegate: NSObject, PlatformApplicationDelegate, RemoteNotificationRegistering, UserNotificationAuthorizing, UNUserNotificationCenterDelegate {
    private(set) var store: AppStore!
    private(set) lazy var launchConfiguration = AppLaunchConfiguration(startupMode: store.startupMode)

    override convenience init() {
        let configuration = AppLaunchConfiguration()
        self.init(configuration: configuration) {
            AppStore.launched(configuration: configuration, remoteNotificationRegistrar: $0)
        }
    }

    convenience init(makeStore: (AppDelegate) -> AppStore) {
        self.init(configuration: nil, makeStore: makeStore)
    }

    private init(configuration: AppLaunchConfiguration?, makeStore: (AppDelegate) -> AppStore) {
        super.init()
        if let configuration { launchConfiguration = configuration }
        store = makeStore(self)
        tokenReceiver = store
        notificationPresenter = store
    }

    weak var tokenReceiver: (any PushDeviceTokenReceiving)?
    weak var notificationPresenter: (any PushNotificationPresentationHandling)?

    #if canImport(UIKit)
    func application(
        _: UIApplication,
        didFinishLaunchingWithOptions _: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(_: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        BackgroundTransferEvents.handle(identifier: identifier, completion: completionHandler)
    }

    func registerForRemoteNotifications() {
        UIApplication.shared.registerForRemoteNotifications()
    }

    func application(_: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task { [weak self] in
            await self?.tokenReceiver?.receiveAPNSToken(token)
        }
    }

    func application(_: UIApplication, didFailToRegisterForRemoteNotificationsWithError _: Error) {
        Task { [weak self] in
            await self?.tokenReceiver?.remoteNotificationRegistrationFailed()
        }
    }
    #elseif canImport(AppKit)
    func applicationDidFinishLaunching(_: Notification) {
        UNUserNotificationCenter.current().delegate = self
    }

    func registerForRemoteNotifications() {
        NSApplication.shared.registerForRemoteNotifications()
    }

    func application(_: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task { [weak self] in
            await self?.tokenReceiver?.receiveAPNSToken(token)
        }
    }

    func application(_: NSApplication, didFailToRegisterForRemoteNotificationsWithError _: Error) {
        Task { [weak self] in
            await self?.tokenReceiver?.remoteNotificationRegistrationFailed()
        }
    }
    #endif

    func requestAlertAuthorization() async -> Bool {
        do {
            return try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound, .badge])
        } catch {
            return false
        }
    }

    func userNotificationCenter(
        _: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let roomID = PushNotificationAlertPayload.targetRoomID(from: notification.request.content.userInfo)
        let shouldPresent = notificationPresenter?.shouldPresentForegroundNotification(for: roomID) ?? true
        return shouldPresent ? [.banner, .list, .sound] : []
    }

    func userNotificationCenter(
        _: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let isDefaultTap = response.actionIdentifier == UNNotificationDefaultActionIdentifier
        let userInfo = response.notification.request.content.userInfo
        let roomID = PushNotificationAlertPayload.targetRoomID(from: userInfo)
        let messageID = PushNotificationAlertPayload.targetMessageID(from: userInfo)
        if isDefaultTap, let roomID {
            notificationPresenter?.openConversationFromNotification(roomID: roomID, messageID: messageID)
        }
    }
}
