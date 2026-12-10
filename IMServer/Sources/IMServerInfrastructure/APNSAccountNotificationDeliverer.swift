import FluentKit
import Foundation
import IMCore
import IMServerApplication
import IMServerContracts
import SQLKit

/// 持久化账号离线通知（`im.account_notification_outbox`）的 APNs `alert` 投递器。
///
/// 每次投递前重新复核目标账号状态、房间成员资格（含提交时成员修订与当前成员状态）、会话静音、已读水位与消息撤回状态；
/// 按 `(user_id, source_event_id, device_id)` 记录逐设备幂等回执，使多设备部分瞬时失败重试时不会重复打扰已成功设备。
/// APNs 请求固定采用 `apns-push-type: alert`、`apns-priority: 10` 与 `"mutable-content": 1`，不携带明文消息正文或发送者昵称。
public struct APNSAccountNotificationDeliverer: AccountNotificationDelivering {
    private let database: any Database
    private let endpointStore: any AccountPushEndpointListing
    private let httpClient: any PushHTTPClient
    private let authorizer: any APNSAuthorizer
    private let topic: String
    private let sendTimeout: TimeInterval
    private let now: @Sendable () -> Date

    public init(
        database: any Database,
        endpointStore: any AccountPushEndpointListing,
        httpClient: any PushHTTPClient,
        authorizer: any APNSAuthorizer,
        topic: String,
        sendTimeout: TimeInterval = 10,
        now: @escaping @Sendable () -> Date = Date.init
    ) throws {
        let normalizedTopic = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedTopic.isEmpty,
              normalizedTopic.utf8.count <= 255,
              sendTimeout.isFinite,
              sendTimeout > 0,
              sendTimeout <= 30
        else {
            throw APNSPushProviderError.invalidConfiguration
        }
        self.database = database
        self.endpointStore = endpointStore
        self.httpClient = httpClient
        self.authorizer = authorizer
        self.topic = normalizedTopic
        self.sendTimeout = sendTimeout
        self.now = now
    }

    public func deliver(_ notification: AccountNotification) async throws -> AccountNotificationOutcome {
        try Task.checkCancellation()
        let currentNow = now()
        guard postgresTimestampCanEncode(currentNow),
              let sql = database as? any SQLDatabase,
              let userUUID = notification.userID.uuidValue,
              let roomUUID = notification.roomID.uuidValue,
              let messageUUID = notification.messageID.uuidValue,
              let roomSequence = Int64(exactly: notification.roomSequence),
              let membershipRevision = Int64(exactly: notification.membershipRevision)
        else {
            return .suppressed
        }

        let eligible = try await sql.raw("""
            SELECT (
                NOT EXISTS (SELECT 1 FROM im.account_disables AS d WHERE d.user_id = \(bind: userUUID))
                AND EXISTS (
                    SELECT 1 FROM im.rooms AS r
                    JOIN im.room_memberships AS active_m
                      ON active_m.room_id = r.room_id
                     AND active_m.user_id = \(bind: userUUID)
                     AND active_m.left_revision IS NULL
                     AND active_m.joined_revision <= r.membership_revision
                    WHERE r.room_id = \(bind: roomUUID)
                      AND r.dissolved_at IS NULL
                )
                AND EXISTS (
                    SELECT 1 FROM im.room_memberships AS hist_m
                    WHERE hist_m.room_id = \(bind: roomUUID)
                      AND hist_m.user_id = \(bind: userUUID)
                      AND hist_m.joined_revision <= \(bind: membershipRevision)
                      AND (hist_m.left_revision IS NULL OR hist_m.left_revision > \(bind: membershipRevision))
                )
                AND NOT EXISTS (
                    SELECT 1 FROM im.user_room_preferences AS pref
                    WHERE pref.room_id = \(bind: roomUUID)
                      AND pref.user_id = \(bind: userUUID)
                      AND pref.mute_until > \(bind: currentNow)
                )
                AND NOT EXISTS (
                    SELECT 1 FROM im.room_read_receipts AS rr
                    WHERE rr.room_id = \(bind: roomUUID)
                      AND rr.user_id = \(bind: userUUID)
                      AND rr.read_through_room_sequence >= \(bind: roomSequence)
                )
                AND EXISTS (
                    SELECT 1 FROM im.messages AS msg
                    WHERE msg.room_id = \(bind: roomUUID)
                      AND msg.message_id = \(bind: messageUUID)
                      AND msg.withdrawn_at IS NULL
                )
            ) AS eligible
            """).first(decoding: NotificationEligibilityRow.self)?.eligible == true
        guard eligible else {
            return .suppressed
        }

        try Task.checkCancellation()
        let activeEndpoints = try await endpointStore.activeEndpoints(for: notification.userID, now: currentNow)
        guard !activeEndpoints.isEmpty else {
            return .suppressed
        }

        let completedRows = try await sql.raw("""
            SELECT device_id
            FROM im.account_notification_deliveries
            WHERE user_id = \(bind: userUUID)
              AND source_event_id = \(bind: notification.eventID)
            """).all(decoding: CompletedNotificationDeviceRow.self)
        let completedDeviceIDs = Set(completedRows.map(\.deviceID))
        let pendingEndpoints = activeEndpoints.filter { endpoint in
            guard let deviceUUID = endpoint.deviceID.uuidValue else { return false }
            return !completedDeviceIDs.contains(deviceUUID)
        }
        guard !pendingEndpoints.isEmpty else {
            return .accepted
        }

        let authorization = try authorizer.authorizationValue(now: currentNow)
        let badgeCount = try await queryAccountUnreadBadgeCount(
            userUUID: userUUID,
            now: currentNow,
            on: sql
        )
        let fallbackBody = notification.isMention
            ? APNSAlertWireSupport.fallbackMentionBody
            : APNSAlertWireSupport.fallbackMessageBody
        let metadata: [String: Any] = [
            "v": 1,
            "user_id": userUUID.uuidString.lowercased(),
            "room_id": roomUUID.uuidString.lowercased(),
            "message_id": messageUUID.uuidString.lowercased(),
            "room_sequence": roomSequence,
            "is_mention": notification.isMention,
        ]
        let collapseID = messageUUID.uuidString.lowercased()
        let threadID = roomUUID.uuidString.lowercased()

        var anyTransientFailure = false
        var anyDelivered = !completedDeviceIDs.isEmpty

        for endpoint in pendingEndpoints {
            try Task.checkCancellation()
            guard let deviceUUID = endpoint.deviceID.uuidValue else { continue }
            guard endpoint.provider == .apns,
                  APNSAlertWireSupport.validAPNSToken(endpoint.token),
                  let url = APNSAlertWireSupport.endpointURL(for: endpoint)
            else {
                try await endpointStore.disable(endpoint, now: now())
                try await recordDelivery(
                    userID: userUUID,
                    sourceEventID: notification.eventID,
                    deviceID: deviceUUID,
                    generation: endpoint.generation,
                    status: "suppressed",
                    on: sql
                )
                continue
            }

            let request = try APNSAlertWireSupport.makeAlertRequest(
                url: url,
                authorization: authorization,
                topic: topic,
                collapseID: collapseID,
                threadID: threadID,
                fallbackBody: fallbackBody,
                badge: badgeCount,
                metadata: metadata
            )
            do {
                let response = try await executeWithDeadline(request)
                if (200...299).contains(response.statusCode) {
                    anyDelivered = true
                    try await recordDelivery(
                        userID: userUUID,
                        sourceEventID: notification.eventID,
                        deviceID: deviceUUID,
                        generation: endpoint.generation,
                        status: "sent",
                        on: sql
                    )
                } else if APNSAlertWireSupport.isTerminalEndpointRejection(
                    statusCode: response.statusCode,
                    body: response.body
                ) {
                    try await endpointStore.disable(endpoint, now: now())
                    try await recordDelivery(
                        userID: userUUID,
                        sourceEventID: notification.eventID,
                        deviceID: deviceUUID,
                        generation: endpoint.generation,
                        status: "suppressed",
                        on: sql
                    )
                } else {
                    anyTransientFailure = true
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                anyTransientFailure = true
            }
        }

        if anyTransientFailure {
            return .retry
        }
        return anyDelivered ? .accepted : .suppressed
    }

    private func executeWithDeadline(_ request: PushHTTPRequest) async throws -> PushHTTPResponse {
        try await withThrowingTaskGroup(of: PushHTTPResponse.self) { group in
            group.addTask { try await httpClient.execute(request) }
            group.addTask {
                try await Task.sleep(for: .seconds(sendTimeout))
                throw APNSPushProviderError.providerRejected
            }
            guard let first = try await group.next() else {
                throw APNSPushProviderError.providerRejected
            }
            group.cancelAll()
            return first
        }
    }

    private func recordDelivery(
        userID: UUID,
        sourceEventID: UUID,
        deviceID: UUID,
        generation: UUID,
        status: String,
        on sql: any SQLDatabase
    ) async throws {
        let recordedAt = now()
        guard postgresTimestampCanEncode(recordedAt) else { return }
        try await sql.raw("""
            INSERT INTO im.account_notification_deliveries
                (user_id, source_event_id, device_id, endpoint_generation, status, delivered_at)
            VALUES
                (\(bind: userID), \(bind: sourceEventID), \(bind: deviceID),
                 \(bind: generation), \(bind: status), \(bind: recordedAt))
            ON CONFLICT (user_id, source_event_id, device_id) DO NOTHING
            """).run()
    }
}

private struct NotificationEligibilityRow: Decodable {
    let eligible: Bool
}

private struct CompletedNotificationDeviceRow: Decodable {
    let deviceID: UUID
    enum CodingKeys: String, CodingKey { case deviceID = "device_id" }
}
