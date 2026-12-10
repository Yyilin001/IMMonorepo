import Foundation
import IMClientKit
import IMCore
import OSLog
import UIKit
import UserNotifications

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
@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate, RemoteNotificationRegistering, UserNotificationAuthorizing, UNUserNotificationCenterDelegate {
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
        wakeHandler = store
        notificationPresenter = store
    }

    weak var tokenReceiver: (any PushDeviceTokenReceiving)?
    weak var wakeHandler: (any PushWakeHandling)?
    weak var notificationPresenter: (any PushNotificationPresentationHandling)?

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

    func requestAlertAuthorization() async -> Bool {
        do {
            return try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound, .badge])
        } catch {
            return false
        }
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

    func application(
        _: UIApplication,
        didReceiveRemoteNotification _: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        Logger(subsystem: "com.stskcxfz.imapp", category: "BackgroundWake")
            .notice("Received system remote-notification fetch callback")
        Task { [weak self] in
            guard let handler = self?.wakeHandler else {
                completionHandler(.noData)
                return
            }
            completionHandler(await handler.handlePushWake())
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
        if let wakeHandler {
            _ = await wakeHandler.handlePushWake()
        }
    }
}
