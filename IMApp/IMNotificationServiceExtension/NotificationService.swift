import Foundation
import IMCoreIdentifiers
import IMNotificationRuntime
import os
import UserNotifications

/// 离线消息富化系统扩展（`com.apple.usernotifications.service`）。
///
/// 线上 APNs `alert` 载荷仅携带不透明 UUID 与兜底提醒文案；扩展在独立轻量进程内通过锁屏可读的最小权限 `pullSecret`
/// 请求 `POST /api/push-notifications/resolve` 补齐会话标题、发送者与预览正文，并在超时或离线时零丢失回退到兜底提醒。
final class NotificationService: UNNotificationServiceExtension, @unchecked Sendable {
    private let coordinator = PushNotificationDeliveryCoordinator()
    private let cachedEnricher = OSAllocatedUnfairLock<PushNotificationContentEnricher?>(initialState: nil)

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        coordinator.deliver(
            request: request,
            enricher: enricher(),
            contentHandler: contentHandler
        )
    }

    override func serviceExtensionTimeWillExpire() {
        coordinator.expireAll()
    }

    private func enricher() -> PushNotificationContentEnricher {
        cachedEnricher.withLock { state in
            if let existing = state {
                return existing
            }
            let created = Self.makeEnricher()
            state = created
            return created
        }
    }

    private static func makeEnricher(bundle: Bundle = .main) -> PushNotificationContentEnricher {
        let rawService = (bundle.object(forInfoDictionaryKey: "IMKeychainService") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let service = (rawService?.isEmpty == false)
            ? rawService!
            : KeychainNotificationServiceCredentialStore.defaultService
        let accessGroup = bundle.object(forInfoDictionaryKey: "IMSharedKeychainAccessGroup") as? String
        let rawAppGroup = (bundle.object(forInfoDictionaryKey: "IMAppGroupIdentifier") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let appGroupIdentifier = (rawAppGroup?.isEmpty == false)
            ? rawAppGroup!
            : KeychainNotificationServiceCredentialStore.defaultAppGroupIdentifier
        let store = KeychainNotificationServiceCredentialStore(
            service: service,
            accessGroup: accessGroup,
            appGroupIdentifier: appGroupIdentifier
        )
        return PushNotificationContentEnricher(
            credentialStore: store,
            resolver: HTTPPushNotificationResolveClient(),
            timeout: .seconds(20)
        )
    }
}
