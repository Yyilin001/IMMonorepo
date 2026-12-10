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

        guard let preflight = try await sql.raw("""
            WITH gate AS (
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
            )
            SELECT gate.eligible,
                   CASE
                       WHEN gate.eligible THEN ARRAY(
                           SELECT d.device_id
                           FROM im.account_notification_deliveries AS d
                           WHERE d.user_id = \(bind: userUUID)
                             AND d.source_event_id = \(bind: notification.eventID)
                       )::uuid[]
                       ELSE ARRAY[]::uuid[]
                   END AS completed_device_ids
            FROM gate
            """).first(decoding: NotificationPreflightRow.self),
              preflight.eligible
        else {
            return .suppressed
        }

        try Task.checkCancellation()
        let activeEndpoints = try await endpointStore.activeEndpoints(for: notification.userID, now: currentNow)
        guard !activeEndpoints.isEmpty else {
            return .suppressed
        }

        let completedDeviceIDs = Set(preflight.completedDeviceIDs)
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
        var receipts: [DeliveryReceipt] = []
        receipts.reserveCapacity(pendingEndpoints.count)
        var endpointsToDisable: [PushDeviceEndpoint] = []
        var preparedSends: [(endpoint: PushDeviceEndpoint, deviceUUID: UUID, request: PushHTTPRequest)] = []
        preparedSends.reserveCapacity(pendingEndpoints.count)

        for endpoint in pendingEndpoints {
            try Task.checkCancellation()
            guard let deviceUUID = endpoint.deviceID.uuidValue else { continue }
            guard endpoint.provider == .apns,
                  APNSAlertWireSupport.validAPNSToken(endpoint.token),
                  let url = APNSAlertWireSupport.endpointURL(for: endpoint)
            else {
                endpointsToDisable.append(endpoint)
                receipts.append(.init(deviceID: deviceUUID, generation: endpoint.generation, status: "suppressed"))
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
            preparedSends.append((endpoint: endpoint, deviceUUID: deviceUUID, request: request))
        }

        if preparedSends.count == 1 {
            let item = preparedSends[0]
            switch try await sendToEndpoint(item.endpoint, deviceUUID: item.deviceUUID, request: item.request) {
            case .delivered(let receipt):
                anyDelivered = true
                receipts.append(receipt)
            case .terminalRejected(let endpoint, let receipt):
                endpointsToDisable.append(endpoint)
                receipts.append(receipt)
            case .transientFailure:
                anyTransientFailure = true
            }
        } else if !preparedSends.isEmpty {
            let maxConcurrentEndpoints = min(8, preparedSends.count)
            try await withThrowingTaskGroup(of: EndpointSendOutcome.self) { group in
                var iterator = preparedSends.makeIterator()

                func enqueueNext() throws {
                    guard let item = iterator.next() else { return }
                    try Task.checkCancellation()
                    group.addTask {
                        try await sendToEndpoint(item.endpoint, deviceUUID: item.deviceUUID, request: item.request)
                    }
                }

                for _ in 0..<maxConcurrentEndpoints {
                    try enqueueNext()
                }

                while let outcome = try await group.next() {
                    switch outcome {
                    case .delivered(let receipt):
                        anyDelivered = true
                        receipts.append(receipt)
                    case .terminalRejected(let endpoint, let receipt):
                        endpointsToDisable.append(endpoint)
                        receipts.append(receipt)
                    case .transientFailure:
                        anyTransientFailure = true
                    }
                    try enqueueNext()
                }
            }
        }

        for endpoint in endpointsToDisable {
            try await endpointStore.disable(endpoint, now: now())
        }
        if !receipts.isEmpty {
            try await recordDeliveries(
                userID: userUUID,
                sourceEventID: notification.eventID,
                receipts: receipts,
                on: sql
            )
        }

        if anyTransientFailure {
            return .retry
        }
        return anyDelivered ? .accepted : .suppressed
    }

    private func sendToEndpoint(
        _ endpoint: PushDeviceEndpoint,
        deviceUUID: UUID,
        request: PushHTTPRequest
    ) async throws -> EndpointSendOutcome {
        try Task.checkCancellation()
        do {
            let response = try await executeWithDeadline(request)
            if (200...299).contains(response.statusCode) {
                return .delivered(.init(deviceID: deviceUUID, generation: endpoint.generation, status: "sent"))
            }
            // HTTP 429 (TooManyRequests / TooManyProviderTokenUpdates) and 5xx are transient
            // provider responses and must never disable the device endpoint.
            if APNSAlertWireSupport.isTerminalEndpointRejection(
                statusCode: response.statusCode,
                body: response.body
            ) {
                return .terminalRejected(
                    endpoint,
                    .init(deviceID: deviceUUID, generation: endpoint.generation, status: "suppressed")
                )
            }
            return .transientFailure
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .transientFailure
        }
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

    private func recordDeliveries(
        userID: UUID,
        sourceEventID: UUID,
        receipts: [DeliveryReceipt],
        on sql: any SQLDatabase
    ) async throws {
        guard !receipts.isEmpty else { return }
        let recordedAt = now()
        guard postgresTimestampCanEncode(recordedAt) else { return }
        if receipts.count == 1 {
            let receipt = receipts[0]
            try await sql.raw("""
                INSERT INTO im.account_notification_deliveries
                    (user_id, source_event_id, device_id, endpoint_generation, status, delivered_at)
                VALUES
                    (\(bind: userID), \(bind: sourceEventID), \(bind: receipt.deviceID),
                     \(bind: receipt.generation), \(bind: receipt.status), \(bind: recordedAt))
                ON CONFLICT (user_id, source_event_id, device_id) DO NOTHING
                """).run()
            return
        }
        let deviceIDs = receipts.map(\.deviceID)
        let generations = receipts.map(\.generation)
        let statuses = receipts.map(\.status)
        try await sql.raw("""
            INSERT INTO im.account_notification_deliveries
                (user_id, source_event_id, device_id, endpoint_generation, status, delivered_at)
            SELECT \(bind: userID),
                   \(bind: sourceEventID),
                   batch.device_id,
                   batch.endpoint_generation,
                   batch.status,
                   \(bind: recordedAt)
            FROM unnest(\(bind: deviceIDs)::uuid[], \(bind: generations)::uuid[], \(bind: statuses)::text[])
                AS batch(device_id, endpoint_generation, status)
            ON CONFLICT (user_id, source_event_id, device_id) DO NOTHING
            """).run()
    }
}

private struct DeliveryReceipt: Sendable {
    let deviceID: UUID
    let generation: UUID
    let status: String
}

private enum EndpointSendOutcome: Sendable {
    case delivered(DeliveryReceipt)
    case terminalRejected(PushDeviceEndpoint, DeliveryReceipt)
    case transientFailure
}

private struct NotificationPreflightRow: Decodable {
    let eligible: Bool
    let completedDeviceIDs: [UUID]

    enum CodingKeys: String, CodingKey {
        case eligible
        case completedDeviceIDs = "completed_device_ids"
    }
}
