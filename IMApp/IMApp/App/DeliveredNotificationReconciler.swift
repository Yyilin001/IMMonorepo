import Foundation
import IMClientKit
import IMCore
import UserNotifications

/// 已送达系统通知的提取摘要，用于跨隔离域进行无副作用对账。
struct DeliveredNotificationDescriptor: Equatable, Sendable {
    let identifier: String
    let roomID: RoomID?
    let messageID: MessageID?
    let roomSequence: UInt64?

    init(
        identifier: String,
        roomID: RoomID?,
        messageID: MessageID?,
        roomSequence: UInt64?
    ) {
        self.identifier = identifier
        self.roomID = roomID
        self.messageID = messageID
        self.roomSequence = roomSequence
    }

    init(
        identifier: String,
        threadIdentifier: String,
        userInfo: [AnyHashable: Any]
    ) {
        let payload = PushNotificationAlertPayload(userInfo: userInfo)
        let resolvedRoom = PushNotificationAlertPayload.targetRoomID(from: userInfo)
            ?? (threadIdentifier.isEmpty ? nil : try? RoomID(threadIdentifier))
        let resolvedMessage = PushNotificationAlertPayload.targetMessageID(from: userInfo)
        let resolvedSequence = payload?.roomSequence ?? Self.extractRoomSequence(from: userInfo)
        self.init(
            identifier: identifier,
            roomID: resolvedRoom,
            messageID: resolvedMessage,
            roomSequence: resolvedSequence
        )
    }

    private static func extractRoomSequence(from userInfo: [AnyHashable: Any]) -> UInt64? {
        if let im = userInfo[PushNotificationAlertPayload.metadataKey] as? [AnyHashable: Any],
           let parsed = parseSequenceValue(im["room_sequence"]) {
            return parsed
        }
        return parseSequenceValue(userInfo["room_sequence"])
    }

    private static func parseSequenceValue(_ raw: Any?) -> UInt64? {
        if let seq = raw as? UInt64, seq > 0 { return seq }
        if let seq = raw as? Int, seq > 0 { return UInt64(seq) }
        if let seq = raw as? Int64, seq > 0 { return UInt64(seq) }
        if let num = raw as? NSNumber, num.int64Value > 0 { return UInt64(num.int64Value) }
        return nil
    }
}

/// 系统已送达通知中心抽象，默认委托给 `UNUserNotificationCenter.current()`，单测可注入内存桩。
protocol DeliveredNotificationCenterProviding: Sendable {
    func deliveredDescriptors() async -> [DeliveredNotificationDescriptor]
    func removeDeliveredNotifications(withIdentifiers identifiers: [String])
    func removeAllDeliveredNotifications()
}

struct SystemDeliveredNotificationCenter: DeliveredNotificationCenterProviding {
    func deliveredDescriptors() async -> [DeliveredNotificationDescriptor] {
        let notifications = await UNUserNotificationCenter.current().deliveredNotifications()
        return notifications.map { notification in
            let request = notification.request
            let content = request.content
            return DeliveredNotificationDescriptor(
                identifier: request.identifier,
                threadIdentifier: content.threadIdentifier,
                userInfo: content.userInfo
            )
        }
    }

    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    func removeAllDeliveredNotifications() {
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
    }
}

/// 轻量的已送达通知生命周期对账器：
/// - 退出登录时清空全部锁屏/通知中心残留提醒；
/// - 会话阅读推进水位、多端同步推进已读水位、或会话未读清零时移除对应已读通知；
/// - 收到消息撤回时移除对应 `MessageID` 的已送达通知。
struct DeliveredNotificationReconciler: Sendable {
    static let shared = DeliveredNotificationReconciler()

    private let center: any DeliveredNotificationCenterProviding

    init(center: any DeliveredNotificationCenterProviding = SystemDeliveredNotificationCenter()) {
        self.center = center
    }

    func removeAllDelivered() {
        center.removeAllDeliveredNotifications()
    }

    func reconcileRead(roomID: RoomID, readThroughSequence: UInt64? = nil) async {
        let descriptors = await center.deliveredDescriptors()
        guard !descriptors.isEmpty else { return }
        let matched = descriptors.compactMap { descriptor -> String? in
            guard descriptor.roomID == roomID else { return nil }
            if let readThroughSequence, let notificationSequence = descriptor.roomSequence {
                return notificationSequence <= readThroughSequence ? descriptor.identifier : nil
            }
            return descriptor.identifier
        }
        if !matched.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: matched)
        }
    }

    func reconcileZeroUnreadRooms(_ roomIDs: Set<RoomID>) async {
        guard !roomIDs.isEmpty else { return }
        let descriptors = await center.deliveredDescriptors()
        guard !descriptors.isEmpty else { return }
        let matched = descriptors.compactMap { descriptor -> String? in
            guard let roomID = descriptor.roomID, roomIDs.contains(roomID) else { return nil }
            return descriptor.identifier
        }
        if !matched.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: matched)
        }
    }

    func reconcileWithdrawnMessage(_ messageID: MessageID) async {
        await reconcileWithdrawnMessages([messageID])
    }

    func reconcileWithdrawnMessages(_ messageIDs: Set<MessageID>) async {
        guard !messageIDs.isEmpty else { return }
        let descriptors = await center.deliveredDescriptors()
        guard !descriptors.isEmpty else { return }
        let matched = descriptors.compactMap { descriptor -> String? in
            guard let candidate = descriptor.messageID, messageIDs.contains(candidate) else { return nil }
            return descriptor.identifier
        }
        if !matched.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: matched)
        }
    }

    func reconcile(
        with localStore: GRDBLocalSyncStore,
        zeroUnreadRooms: Set<RoomID> = []
    ) async {
        let descriptors = await center.deliveredDescriptors()
        guard !descriptors.isEmpty else { return }
        let candidateRooms = Set(descriptors.compactMap(\.roomID))
        let candidateMessages = Set(descriptors.compactMap(\.messageID))
        let status = try? await localStore.deliveredNotificationProjectionStatus(
            roomIDs: candidateRooms,
            messageIDs: candidateMessages
        )
        let matched = descriptors.compactMap { descriptor -> String? in
            if let roomID = descriptor.roomID {
                if zeroUnreadRooms.contains(roomID) {
                    return descriptor.identifier
                }
                if let watermark = status?.readThroughByRoom[roomID], watermark > 0 {
                    if let seq = descriptor.roomSequence {
                        if seq <= watermark { return descriptor.identifier }
                    } else {
                        return descriptor.identifier
                    }
                }
            }
            if let messageID = descriptor.messageID,
               status?.withdrawnMessageIDs.contains(messageID) == true {
                return descriptor.identifier
            }
            return nil
        }
        if !matched.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: matched)
        }
    }
}
