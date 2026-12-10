import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IMCore

/// `POST /api/push-notifications/resolve` 的有界 HTTPS 客户端实现，供 `NotificationServiceExtension` 使用。
///
/// 单次 HTTP 请求默认 8s 超时（总富化预算 20s），对瞬时网络异常或 5xx 响应（排除 401/403/404 等确定性拒绝）自动执行 1 次快速退避重试。
public struct HTTPPushNotificationResolveClient: PushNotificationResolving, Sendable {
    public static let defaultPerAttemptTimeout: TimeInterval = 8
    public static let defaultRetryBackoff: Duration = .milliseconds(300)

    private let executor: HTTPExecutor
    private let perAttemptTimeout: TimeInterval
    private let maxAttempts: Int
    private let retryBackoff: Duration

    public init(
        session: URLSession = SecureURLSession.account,
        perAttemptTimeout: TimeInterval = HTTPPushNotificationResolveClient.defaultPerAttemptTimeout,
        maxAttempts: Int = 2,
        retryBackoff: Duration = HTTPPushNotificationResolveClient.defaultRetryBackoff
    ) {
        self.init(
            executor: HTTPExecutor(session: session),
            perAttemptTimeout: perAttemptTimeout,
            maxAttempts: maxAttempts,
            retryBackoff: retryBackoff
        )
    }

    public init(
        executor: HTTPExecutor,
        perAttemptTimeout: TimeInterval = HTTPPushNotificationResolveClient.defaultPerAttemptTimeout,
        maxAttempts: Int = 2,
        retryBackoff: Duration = HTTPPushNotificationResolveClient.defaultRetryBackoff
    ) {
        self.executor = executor
        self.perAttemptTimeout = max(0.05, perAttemptTimeout)
        self.maxAttempts = max(1, maxAttempts)
        self.retryBackoff = retryBackoff
    }

    public func resolve(
        credential: NotificationServiceCredential,
        roomID: RoomID,
        messageID: MessageID,
        deadline: ContinuousClock.Instant? = nil
    ) async throws -> ClientResolvedPushNotification {
        try Task.checkCancellation()
        guard credential.accountBaseURL.scheme?.lowercased() == "https",
              credential.accountBaseURL.host != nil
        else {
            throw ClientPushNotificationResolveError.invalidEndpoint
        }
        let url = credential.accountBaseURL
            .appendingPathComponent("api")
            .appendingPathComponent("push-notifications")
            .appendingPathComponent("resolve")

        struct RequestBody: Encodable {
            let roomID: String
            let messageID: String
        }

        let bodyData = try JSONEncoder().encode(
            RequestBody(roomID: roomID.rawValue, messageID: messageID.rawValue)
        )

        var lastError: ClientPushNotificationResolveError = .networkFailure
        for attempt in 0..<maxAttempts {
            try Task.checkCancellation()
            let now = ContinuousClock.now
            let attemptTimeout: TimeInterval
            let attemptDeadline: ContinuousClock.Instant
            if let deadline {
                let remaining = now.duration(to: deadline)
                guard remaining > .zero else {
                    throw ClientPushNotificationResolveError.timedOut
                }
                let remainingSeconds = Double(remaining.components.seconds)
                    + Double(remaining.components.attoseconds) * 1e-18
                attemptTimeout = min(perAttemptTimeout, max(0.05, remainingSeconds))
                let attemptDuration = Duration.milliseconds(Int64((attemptTimeout * 1_000).rounded(.up)))
                attemptDeadline = min(deadline, now.advanced(by: attemptDuration))
            } else {
                attemptTimeout = perAttemptTimeout
                attemptDeadline = now.advanced(by: .milliseconds(Int64((perAttemptTimeout * 1_000).rounded(.up))))
            }

            var request = URLRequest(
                url: url,
                cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                timeoutInterval: attemptTimeout
            )
            request.httpMethod = "POST"
            request.setValue("Bearer \(credential.pullSecret)", forHTTPHeaderField: "Authorization")
            request.setValue(credential.deviceID.rawValue, forHTTPHeaderField: "X-IM-Device-ID")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
            request.setValue("no-cache", forHTTPHeaderField: "Pragma")
            HTTPRequestDeadline.attach(attemptDeadline, to: &request)
            request.httpBody = bodyData

            let data: Data
            let response: HTTPURLResponse
            do {
                (data, response) = try await executor.execute(
                    request,
                    budget: .init(timeout: attemptTimeout, maximumResponseBytes: 16_384),
                    service: "pushNotifications"
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = .networkFailure
                if try await sleepBeforeRetryIfAllowed(attempt: attempt, deadline: deadline) {
                    continue
                }
                throw lastError
            }

            switch response.statusCode {
            case 200:
                guard data.count <= 16_384,
                      let decoded = try? JSONDecoder().decode(ClientResolvedPushNotification.self, from: data)
                else {
                    throw ClientPushNotificationResolveError.invalidResponse
                }
                return decoded
            case 401:
                throw ClientPushNotificationResolveError.unauthorized
            case 403:
                throw ClientPushNotificationResolveError.forbidden
            case 404:
                throw ClientPushNotificationResolveError.notFound
            case 500...599:
                lastError = .networkFailure
                if try await sleepBeforeRetryIfAllowed(attempt: attempt, deadline: deadline) {
                    continue
                }
                throw lastError
            default:
                throw ClientPushNotificationResolveError.networkFailure
            }
        }
        throw lastError
    }

    private func sleepBeforeRetryIfAllowed(
        attempt: Int,
        deadline: ContinuousClock.Instant?
    ) async throws -> Bool {
        guard attempt + 1 < maxAttempts else { return false }
        if let deadline, ContinuousClock.now.advanced(by: retryBackoff) >= deadline {
            return false
        }
        try await ContinuousClock().sleep(for: retryBackoff)
        return true
    }
}
