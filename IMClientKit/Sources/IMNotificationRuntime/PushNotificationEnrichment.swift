import Crypto
import Foundation
import IMClientPlatform
import IMCoreIdentifiers
#if canImport(Security)
import Security
#endif
#if canImport(UserNotifications)
import UserNotifications
#endif

/// APNs `alert`（`mutable-content: 1`）自定义 `"im"` 元数据载荷。
///
/// 线上仅传输不透明会话/消息 UUID、序号与提及标记，不包含任何明文聊天内容或发送者昵称。
public struct PushNotificationAlertPayload: Equatable, Sendable {
    public static let currentVersion = 1
    public static let metadataKey = "im"
    public static let deepLinkRoomIDKey = "im_room_id"
    public static let deepLinkMessageIDKey = "im_message_id"

    public let userID: UserID
    public let roomID: RoomID
    public let messageID: MessageID
    public let roomSequence: UInt64
    public let isMention: Bool

    public init(
        userID: UserID,
        roomID: RoomID,
        messageID: MessageID,
        roomSequence: UInt64,
        isMention: Bool
    ) {
        self.userID = userID
        self.roomID = roomID
        self.messageID = messageID
        self.roomSequence = roomSequence
        self.isMention = isMention
    }

    /// 从 `UNNotificationContent.userInfo` 解析强类型推送元数据。
    public init?(userInfo: [AnyHashable: Any]) {
        guard let im = userInfo[Self.metadataKey] as? [AnyHashable: Any] else {
            return nil
        }
        let version: Int?
        if let v = im["v"] as? Int {
            version = v
        } else if let n = im["v"] as? NSNumber {
            version = n.intValue
        } else {
            version = nil
        }
        guard version == Self.currentVersion,
              let rawUser = im["user_id"] as? String,
              let userUUID = UUID(uuidString: rawUser),
              let rawRoom = im["room_id"] as? String,
              let roomUUID = UUID(uuidString: rawRoom),
              let rawMessage = im["message_id"] as? String,
              let messageUUID = UUID(uuidString: rawMessage)
        else {
            return nil
        }
        let parsedSequence: UInt64?
        if let seq = im["room_sequence"] as? UInt64 {
            parsedSequence = seq
        } else if let seq = im["room_sequence"] as? Int, seq > 0 {
            parsedSequence = UInt64(seq)
        } else if let seq = im["room_sequence"] as? Int64, seq > 0 {
            parsedSequence = UInt64(seq)
        } else if let num = im["room_sequence"] as? NSNumber, num.int64Value > 0 {
            parsedSequence = UInt64(num.int64Value)
        } else {
            parsedSequence = nil
        }
        guard let roomSequence = parsedSequence, roomSequence > 0 else {
            return nil
        }
        let isMention: Bool
        if let flag = im["is_mention"] as? Bool {
            isMention = flag
        } else if let num = im["is_mention"] as? NSNumber {
            isMention = num.boolValue
        } else {
            isMention = false
        }
        self.init(
            userID: UserID(uuid: userUUID),
            roomID: RoomID(uuid: roomUUID),
            messageID: MessageID(uuid: messageUUID),
            roomSequence: roomSequence,
            isMention: isMention
        )
    }

    /// 从富化后或原始 `userInfo` 中提取会话跳转 `RoomID`。
    public static func targetRoomID(from userInfo: [AnyHashable: Any]) -> RoomID? {
        if let raw = userInfo[deepLinkRoomIDKey] as? String,
           let uuid = UUID(uuidString: raw) {
            return RoomID(uuid: uuid)
        }
        return PushNotificationAlertPayload(userInfo: userInfo)?.roomID
    }

    /// 从富化后或原始 `userInfo` 中提取目标 `MessageID`。
    public static func targetMessageID(from userInfo: [AnyHashable: Any]) -> MessageID? {
        if let raw = userInfo[deepLinkMessageIDKey] as? String,
           let uuid = UUID(uuidString: raw) {
            return MessageID(uuid: uuid)
        }
        return PushNotificationAlertPayload(userInfo: userInfo)?.messageID
    }
}

/// 仅供 `NotificationServiceExtension` 在锁屏状态下（`AfterFirstUnlockThisDeviceOnly`）拉取单条通知预览的最小权限凭据。
///
/// 与主应用 `WhenUnlockedThisDeviceOnly` 长期会话令牌物理隔离，登出或关闭推送时立即销毁。
public struct NotificationServiceCredential: Codable, Equatable, Sendable {
    public let userID: UserID
    public let deviceID: DeviceID
    public let accountBaseURL: URL
    public let pullSecret: String

    public init(
        userID: UserID,
        deviceID: DeviceID,
        accountBaseURL: URL,
        pullSecret: String
    ) throws {
        guard accountBaseURL.scheme?.lowercased() == "https",
              accountBaseURL.host != nil,
              (32...256).contains(pullSecret.utf8.count),
              pullSecret.unicodeScalars.allSatisfy({ $0.isASCII && $0.value >= 0x21 && $0.value <= 0x7E })
        else {
            throw NotificationServiceCredentialError.invalidCredential
        }
        self.userID = userID
        self.deviceID = deviceID
        self.accountBaseURL = accountBaseURL
        self.pullSecret = pullSecret
    }

    /// 生成 32 字节密码学随机十六进制拉取密钥（64 个十六进制字符）。
    public static func generatePullSecret() -> String {
        let key = SymmetricKey(size: .bits256)
        return key.withUnsafeBytes { bytes in
            bytes.map { String(format: "%02x", $0) }.joined()
        }
    }
}

public enum NotificationServiceCredentialError: Error, Equatable, Sendable {
    case invalidCredential
    case unavailable
    case malformedRecord
    case unexpectedStatus(Int32)
}

/// 通知富化凭据存储边界。
public protocol NotificationServiceCredentialStoring: Sendable {
    func load() async throws -> NotificationServiceCredential?
    func save(_ credential: NotificationServiceCredential) async throws
    func delete() async throws
}

#if canImport(Security)
/// 基于 Keychain（`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`）与共享 App Group 容器的主应用 / `NotificationServiceExtension` 跨进程凭据存储。
///
/// - 真机具备共享 Keychain Access Group 签名时，优先写入共享 Keychain 访问组；
/// - 模拟器或无 Team 签名导致共享组返回 `errSecMissingEntitlement (-34018)`（或未展开 `$(AppIdentifierPrefix)`）时，
///   自动回退到 `group.com.stskcxfz.imapp` 共享 App Group 容器下的受保护凭据文件，避免回退到进程隔离的 `accessGroup: nil` Keychain；
/// - 若无签名单测环境下 App Group 容器亦返回 `nil`，最终回退至当前进程默认 Keychain。
public actor KeychainNotificationServiceCredentialStore: NotificationServiceCredentialStoring {
    public static let defaultService = "com.stskcxfz.imapp"
    public static let defaultAppGroupIdentifier = "group.com.stskcxfz.imapp"

    struct KeychainBackend: Sendable {
        var load: @Sendable ([String: Any]) -> (status: OSStatus, data: Data?)
        var update: @Sendable ([String: Any], [String: Any]) -> OSStatus
        var add: @Sendable ([String: Any]) -> OSStatus
        var delete: @Sendable ([String: Any]) -> OSStatus

        static let system = Self(
            load: { query in
                var result: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &result)
                return (status, result as? Data)
            },
            update: { query, attributes in
                SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            },
            add: { query in
                SecItemAdd(query as CFDictionary, nil)
            },
            delete: { query in
                SecItemDelete(query as CFDictionary)
            }
        )
    }

    private let service: String
    private let account: String
    private let accessGroup: String?
    private let appGroupIdentifier: String?
    private let containerURLProvider: @Sendable (String) -> URL?
    private let keychain: KeychainBackend

    public init(
        service: String = KeychainNotificationServiceCredentialStore.defaultService,
        account: String = "notification-service-pull-credential",
        accessGroup: String? = nil,
        appGroupIdentifier: String? = KeychainNotificationServiceCredentialStore.defaultAppGroupIdentifier
    ) {
        self.init(
            service: service,
            account: account,
            accessGroup: accessGroup,
            appGroupIdentifier: appGroupIdentifier,
            containerURLProvider: { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) },
            keychain: .system
        )
    }

    init(
        service: String,
        account: String = "notification-service-pull-credential",
        accessGroup: String? = nil,
        appGroupIdentifier: String? = KeychainNotificationServiceCredentialStore.defaultAppGroupIdentifier,
        containerURLProvider: @escaping @Sendable (String) -> URL?,
        keychain: KeychainBackend = .system
    ) {
        self.service = service
        let trimmedGroup = accessGroup?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.accessGroup = (trimmedGroup?.isEmpty == false && trimmedGroup?.contains("$(") == false)
            ? trimmedGroup
            : nil
        let trimmedAppGroup = appGroupIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.appGroupIdentifier = (trimmedAppGroup?.isEmpty == false && trimmedAppGroup?.contains("$(") == false)
            ? trimmedAppGroup
            : nil
        self.account = account
        self.containerURLProvider = containerURLProvider
        self.keychain = keychain
    }

    public func load() throws -> NotificationServiceCredential? {
        if let accessGroup {
            switch try loadItem(accessGroup: accessGroup) {
            case .found(let credential):
                return credential
            case .missingOrGroupUnavailable:
                break
            }
        }
        switch try loadSharedContainerItem() {
        case .found(let credential):
            return credential
        case .missingOrGroupUnavailable:
            break
        }
        switch try loadItem(accessGroup: nil) {
        case .found(let credential):
            return credential
        case .missingOrGroupUnavailable:
            return nil
        }
    }

    public func save(_ credential: NotificationServiceCredential) throws {
        let data: Data
        do {
            data = try JSONEncoder().encode(credential)
        } catch {
            throw NotificationServiceCredentialError.malformedRecord
        }
        if let accessGroup {
            if try saveItem(data, accessGroup: accessGroup, allowMissingEntitlementFallback: true) {
                removeSharedContainerFileIfPresent()
                return
            }
        }
        if try saveSharedContainerItem(data) {
            _ = keychain.delete(baseQuery(accessGroup: nil))
            return
        }
        _ = try saveItem(data, accessGroup: nil, allowMissingEntitlementFallback: false)
    }

    public func delete() throws {
        if let accessGroup {
            let status = keychain.delete(baseQuery(accessGroup: accessGroup))
            if status != errSecSuccess && status != errSecItemNotFound && status != errSecMissingEntitlement {
                throw map(status)
            }
        }
        try deleteSharedContainerItem()
        let fallbackStatus = keychain.delete(baseQuery(accessGroup: nil))
        guard fallbackStatus == errSecSuccess || fallbackStatus == errSecItemNotFound || fallbackStatus == errSecMissingEntitlement else {
            throw map(fallbackStatus)
        }
    }

    private enum LookupResult {
        case found(NotificationServiceCredential)
        case missingOrGroupUnavailable
    }

    private func loadItem(accessGroup: String?) throws -> LookupResult {
        var query = baseQuery(accessGroup: accessGroup)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, rawData) = keychain.load(query)
        if status == errSecItemNotFound || (accessGroup != nil && status == errSecMissingEntitlement) {
            return .missingOrGroupUnavailable
        }
        guard status == errSecSuccess else { throw map(status) }
        guard let data = rawData else {
            throw NotificationServiceCredentialError.malformedRecord
        }
        do {
            return .found(try JSONDecoder().decode(NotificationServiceCredential.self, from: data))
        } catch {
            throw NotificationServiceCredentialError.malformedRecord
        }
    }

    private func saveItem(
        _ data: Data,
        accessGroup: String?,
        allowMissingEntitlementFallback: Bool
    ) throws -> Bool {
        let query = baseQuery(accessGroup: accessGroup)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updateStatus = keychain.update(query, attributes)
        if updateStatus == errSecSuccess { return true }
        if allowMissingEntitlementFallback && updateStatus == errSecMissingEntitlement {
            return false
        }
        guard updateStatus == errSecItemNotFound else { throw map(updateStatus) }

        var insert = query
        insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let insertStatus = keychain.add(insert)
        if insertStatus == errSecSuccess { return true }
        if allowMissingEntitlementFallback && insertStatus == errSecMissingEntitlement {
            return false
        }
        throw map(insertStatus)
    }

    private func sharedCredentialFileURL() -> URL? {
        guard let appGroupIdentifier,
              let containerRoot = containerURLProvider(appGroupIdentifier)
        else {
            return nil
        }
        let digest = SHA256.hash(data: Data("\(service):\(account)".utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return containerRoot
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("IMPushCredentials", isDirectory: true)
            .appendingPathComponent("\(digest).json", isDirectory: false)
    }

    private func loadSharedContainerItem() throws -> LookupResult {
        guard let fileURL = sharedCredentialFileURL() else {
            return .missingOrGroupUnavailable
        }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return .missingOrGroupUnavailable
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return .missingOrGroupUnavailable
        } catch {
            throw NotificationServiceCredentialError.unavailable
        }
        do {
            return .found(try JSONDecoder().decode(NotificationServiceCredential.self, from: data))
        } catch {
            throw NotificationServiceCredentialError.malformedRecord
        }
    }

    private func saveSharedContainerItem(_ data: Data) throws -> Bool {
        guard var fileURL = sharedCredentialFileURL() else {
            return false
        }
        var directoryURL = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            var excluded = URLResourceValues()
            excluded.isExcludedFromBackup = true
            try? directoryURL.setResourceValues(excluded)

            var writeOptions: Data.WritingOptions = [.atomic]
            #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
            writeOptions.insert(.completeFileProtectionUntilFirstUserAuthentication)
            #endif
            try data.write(to: fileURL, options: writeOptions)
            try? fileURL.setResourceValues(excluded)
            return true
        } catch {
            throw NotificationServiceCredentialError.unavailable
        }
    }

    private func removeSharedContainerFileIfPresent() {
        guard let fileURL = sharedCredentialFileURL() else { return }
        try? FileManager.default.removeItem(at: fileURL)
    }

    private func deleteSharedContainerItem() throws {
        guard let fileURL = sharedCredentialFileURL() else { return }
        do {
            try FileManager.default.removeItem(at: fileURL)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return
        } catch {
            throw NotificationServiceCredentialError.unavailable
        }
    }

    private func baseQuery(accessGroup: String?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    private func map(_ status: OSStatus) -> NotificationServiceCredentialError {
        switch status {
        case errSecInteractionNotAllowed, errSecNotAvailable:
            .unavailable
        case errSecDecode:
            .malformedRecord
        default:
            .unexpectedStatus(status)
        }
    }
}
#else
public actor KeychainNotificationServiceCredentialStore: NotificationServiceCredentialStoring {
    public static let defaultService = "com.stskcxfz.imapp"
    public static let defaultAppGroupIdentifier = "group.com.stskcxfz.imapp"

    public init(
        service _: String = KeychainNotificationServiceCredentialStore.defaultService,
        account _: String = "notification-service-pull-credential",
        accessGroup _: String? = nil,
        appGroupIdentifier _: String? = KeychainNotificationServiceCredentialStore.defaultAppGroupIdentifier
    ) {}

    public func load() throws -> NotificationServiceCredential? {
        throw NotificationServiceCredentialError.unavailable
    }

    public func save(_: NotificationServiceCredential) throws {
        throw NotificationServiceCredentialError.unavailable
    }

    public func delete() throws {
        throw NotificationServiceCredentialError.unavailable
    }
}
#endif

/// 客户端解析后的通知展示模型。
public struct ClientResolvedPushNotification: Codable, Equatable, Sendable {
    public let roomKind: ClientRoomKind
    public let title: String
    public let subtitle: String?
    public let body: String
    public let isWithdrawn: Bool
    public let isRoomMuted: Bool
    public let badgeCount: Int?

    public init(
        roomKind: ClientRoomKind,
        title: String,
        subtitle: String?,
        body: String,
        isWithdrawn: Bool,
        isRoomMuted: Bool,
        badgeCount: Int? = nil
    ) {
        self.roomKind = roomKind
        self.title = title
        self.subtitle = subtitle
        self.body = body
        self.isWithdrawn = isWithdrawn
        self.isRoomMuted = isRoomMuted
        self.badgeCount = badgeCount.map { max(0, $0) }
    }
}

/// 远端通知内容解析传输协议。
public protocol PushNotificationResolving: Sendable {
    func resolve(
        credential: NotificationServiceCredential,
        roomID: RoomID,
        messageID: MessageID,
        deadline: ContinuousClock.Instant?
    ) async throws -> ClientResolvedPushNotification
}

/// 富化后的通知展示变更结果，供 `UNNotificationServiceExtension` 直接应用到 `UNMutableNotificationContent`。
public struct PushNotificationEnrichedContent: Equatable, Sendable {
    public let title: String
    public let subtitle: String
    public let body: String
    public let threadIdentifier: String
    public let roomID: RoomID
    public let messageID: MessageID
    public let shouldSilenceSound: Bool
    public let badgeCount: Int?

    public init(
        title: String,
        subtitle: String,
        body: String,
        threadIdentifier: String,
        roomID: RoomID,
        messageID: MessageID,
        shouldSilenceSound: Bool,
        badgeCount: Int? = nil
    ) {
        self.title = title
        self.subtitle = subtitle
        self.body = body
        self.threadIdentifier = threadIdentifier
        self.roomID = roomID
        self.messageID = messageID
        self.shouldSilenceSound = shouldSilenceSound
        self.badgeCount = badgeCount.map { max(0, $0) }
    }
}

/// 独立于 UIKit / UserNotifications 框架的通知内容富化核心引擎。
///
/// 任何网络失败、超时、首次开机未解锁或账号不匹配均安全降级为仅补齐 `threadIdentifier` 与深链字段（或原样保留服务端兜底文案），
/// 确保离线提醒绝不因富化失败而丢失。
public struct PushNotificationContentEnricher: Sendable {
    private let credentialStore: any NotificationServiceCredentialStoring
    private let resolver: any PushNotificationResolving
    private let timeout: Duration

    public init(
        credentialStore: any NotificationServiceCredentialStoring,
        resolver: any PushNotificationResolving,
        timeout: Duration = .seconds(20)
    ) {
        self.credentialStore = credentialStore
        self.resolver = resolver
        self.timeout = timeout
    }

    public func enrich(
        userInfo: [AnyHashable: Any],
        fallbackTitle: String,
        fallbackBody: String
    ) async -> PushNotificationEnrichedContent? {
        guard let payload = PushNotificationAlertPayload(userInfo: userInfo) else {
            return nil
        }
        return await enrich(payload: payload, fallbackTitle: fallbackTitle, fallbackBody: fallbackBody)
    }

    public func enrich(
        payload: PushNotificationAlertPayload,
        fallbackTitle: String,
        fallbackBody: String
    ) async -> PushNotificationEnrichedContent {
        let threadID = payload.roomID.rawValue
        let baseFallback = PushNotificationEnrichedContent(
            title: fallbackTitle.isEmpty ? "新消息" : fallbackTitle,
            subtitle: "",
            body: fallbackBody.isEmpty
                ? (payload.isMention ? "有人在会话中提及了你" : "你收到了一条新消息")
                : fallbackBody,
            threadIdentifier: threadID,
            roomID: payload.roomID,
            messageID: payload.messageID,
            shouldSilenceSound: false
        )

        guard !Task.isCancelled else { return baseFallback }
        guard let credential = try? await credentialStore.load(),
              credential.userID == payload.userID
        else {
            return baseFallback
        }

        let deadline = ContinuousClock.now.advanced(by: timeout)
        do {
            let resolved = try await withThrowingTaskGroup(of: ClientResolvedPushNotification.self) { group in
                group.addTask {
                    try await resolver.resolve(
                        credential: credential,
                        roomID: payload.roomID,
                        messageID: payload.messageID,
                        deadline: deadline
                    )
                }
                group.addTask {
                    try await ContinuousClock().sleep(until: deadline)
                    throw ClientPushNotificationResolveError.timedOut
                }
                guard let first = try await group.next() else {
                    throw ClientPushNotificationResolveError.timedOut
                }
                group.cancelAll()
                return first
            }
            let mentionPrefix = (payload.isMention && !resolved.isWithdrawn) ? "[有人@你] " : ""
            return PushNotificationEnrichedContent(
                title: resolved.title,
                subtitle: resolved.subtitle ?? "",
                body: mentionPrefix + resolved.body,
                threadIdentifier: threadID,
                roomID: payload.roomID,
                messageID: payload.messageID,
                shouldSilenceSound: resolved.isRoomMuted || resolved.isWithdrawn,
                badgeCount: resolved.badgeCount
            )
        } catch {
            return baseFallback
        }
    }
}

public enum ClientPushNotificationResolveError: Error, Equatable, Sendable {
    case invalidEndpoint
    case unauthorized
    case forbidden
    case notFound
    case invalidResponse
    case timedOut
    case networkFailure
}

#if canImport(UserNotifications)
/// `UNNotificationServiceExtension` 多通知并发富化槽位协调器。
///
/// iOS 系统可在同一扩展实例上并发重入多次 `didReceive(_:withContentHandler:)`；
/// 本协调器为每次投递分配独立槽位并在启动异步富化前完成登记，确保乱序返回或系统超时排空时绝不串台、不丢回调。
public final class PushNotificationDeliveryCoordinator: Sendable {
    private struct DeliverySlot: @unchecked Sendable {
        let id: UUID
        let contentHandler: (UNNotificationContent) -> Void
        let bestAttemptContent: UNMutableNotificationContent
        var enrichmentTask: Task<Void, Never>?
    }

    private let slots = Lock<[DeliverySlot]>(initialState: [])

    public init() {}

    /// 当前仍在途的通知槽位数（供测试与诊断观测）。
    public var inFlightCount: Int {
        slots.withLock { $0.count }
    }

    public func deliver(
        request: UNNotificationRequest,
        enricher: PushNotificationContentEnricher,
        contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        guard let mutableContent = (request.content.mutableCopy() as? UNMutableNotificationContent) else {
            contentHandler(request.content)
            return
        }
        guard let payload = PushNotificationAlertPayload(userInfo: mutableContent.userInfo) else {
            contentHandler(mutableContent)
            return
        }

        let fallbackTitle = mutableContent.title
        let fallbackBody = mutableContent.body
        let slotID = UUID()

        slots.withLock { state in
            state.append(
                DeliverySlot(
                    id: slotID,
                    contentHandler: contentHandler,
                    bestAttemptContent: mutableContent,
                    enrichmentTask: nil
                )
            )
        }

        let task = Task { [weak self] in
            let enriched = await enricher.enrich(
                payload: payload,
                fallbackTitle: fallbackTitle,
                fallbackBody: fallbackBody
            )
            self?.finish(slotID: slotID, applying: enriched)
        }

        let alreadyRemoved = slots.withLock { state -> Bool in
            guard let index = state.firstIndex(where: { $0.id == slotID }) else {
                return true
            }
            state[index].enrichmentTask = task
            return false
        }
        if alreadyRemoved {
            task.cancel()
        }
    }

    /// 在 `serviceExtensionTimeWillExpire()` 时按到达顺序取消全部在途任务并立即回退兜底提醒。
    public func expireAll() {
        let expired = slots.withLock { state -> [DeliverySlot] in
            let snapshot = state
            state.removeAll()
            return snapshot
        }
        for slot in expired {
            slot.enrichmentTask?.cancel()
            let content = slot.bestAttemptContent
            if let roomID = PushNotificationAlertPayload.targetRoomID(from: content.userInfo) {
                if content.threadIdentifier.isEmpty {
                    content.threadIdentifier = roomID.rawValue
                }
                content.userInfo[PushNotificationAlertPayload.deepLinkRoomIDKey] = roomID.rawValue
            }
            if let messageID = PushNotificationAlertPayload.targetMessageID(from: content.userInfo) {
                content.userInfo[PushNotificationAlertPayload.deepLinkMessageIDKey] = messageID.rawValue
            }
            slot.contentHandler(content)
        }
    }

    private func finish(slotID: UUID, applying enriched: PushNotificationEnrichedContent) {
        let completed = slots.withLock { state -> DeliverySlot? in
            guard let index = state.firstIndex(where: { $0.id == slotID }) else {
                return nil
            }
            return state.remove(at: index)
        }
        guard let completed else { return }
        let content = completed.bestAttemptContent
        content.title = enriched.title
        content.subtitle = enriched.subtitle
        content.body = enriched.body
        content.threadIdentifier = enriched.threadIdentifier
        content.userInfo[PushNotificationAlertPayload.deepLinkRoomIDKey] = enriched.roomID.rawValue
        content.userInfo[PushNotificationAlertPayload.deepLinkMessageIDKey] = enriched.messageID.rawValue
        if enriched.shouldSilenceSound {
            content.sound = nil
        }
        if let badgeCount = enriched.badgeCount {
            content.badge = NSNumber(value: max(0, badgeCount))
        }
        completed.contentHandler(content)
    }
}
#endif
