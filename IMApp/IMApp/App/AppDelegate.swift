import Foundation
import IMClientKit
import OSLog
import UIKit

/// 承载 `UIApplication` 回调边界的应用推送委托。
///
/// 它绝不记录 APNs 令牌或注册错误：两者都属于敏感端点材料。
@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate, RemoteNotificationRegistering {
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
    }

    weak var tokenReceiver: (any PushDeviceTokenReceiving)?
    weak var wakeHandler: (any PushWakeHandling)?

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
}
