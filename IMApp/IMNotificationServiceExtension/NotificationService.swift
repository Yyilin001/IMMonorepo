import Foundation
import IMClientRuntime
import IMCore
import UserNotifications

/// 离线消息富化系统扩展（`com.apple.usernotifications.service`）。
///
/// 线上 APNs `alert` 载荷仅携带不透明 UUID 与兜底提醒文案；扩展在独立轻量进程内通过锁屏可读的最小权限 `pullSecret`
/// 请求 `POST /api/push-notifications/resolve` 补齐会话标题、发送者与预览正文，并在超时或离线时零丢失回退到兜底提醒。
final class NotificationService: UNNotificationServiceExtension, @unchecked Sendable {
    private let coordinator = PushNotificationDeliveryCoordinator()

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        coordinator.deliver(
            request: request,
            enricher: Self.makeEnricher(),
            contentHandler: contentHandler
        )
    }

    override func serviceExtensionTimeWillExpire() {
        coordinator.expireAll()
    }

    private static func makeEnricher(bundle: Bundle = .main) -> PushNotificationContentEnricher {
        let rawService = (bundle.object(forInfoDictionaryKey: "IMKeychainService") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let service = (rawService?.isEmpty == false) ? rawService! : "com.stskcxfz.imapp"
        let accessGroup = bundle.object(forInfoDictionaryKey: "IMSharedKeychainAccessGroup") as? String
        let store = KeychainNotificationServiceCredentialStore(
            service: service,
            accessGroup: accessGroup
        )
        return PushNotificationContentEnricher(
            credentialStore: store,
            resolver: HTTPPushNotificationResolveClient()
        )
    }
}
