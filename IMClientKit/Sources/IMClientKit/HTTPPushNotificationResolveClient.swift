import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IMCore

/// `POST /api/push-notifications/resolve` 的有界 HTTPS 客户端实现，供 `NotificationServiceExtension` 使用。
public struct HTTPPushNotificationResolveClient: PushNotificationResolving, Sendable {
    private let executor: HTTPExecutor

    public init(session: URLSession = SecureURLSession.account) {
        self.executor = HTTPExecutor(session: session)
    }

    public init(executor: HTTPExecutor) {
        self.executor = executor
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

        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
            timeoutInterval: 15
        )
        request.httpMethod = "POST"
        request.setValue("Bearer \(credential.pullSecret)", forHTTPHeaderField: "Authorization")
        request.setValue(credential.deviceID.rawValue, forHTTPHeaderField: "X-IM-Device-ID")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("no-cache", forHTTPHeaderField: "Pragma")
        HTTPRequestDeadline.attach(deadline, to: &request)
        request.httpBody = try JSONEncoder().encode(
            RequestBody(roomID: roomID.rawValue, messageID: messageID.rawValue)
        )

        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await executor.execute(
                request,
                budget: .init(timeout: 15, maximumResponseBytes: 16_384),
                service: "pushNotifications"
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ClientPushNotificationResolveError.networkFailure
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
        default:
            throw ClientPushNotificationResolveError.networkFailure
        }
    }
}
