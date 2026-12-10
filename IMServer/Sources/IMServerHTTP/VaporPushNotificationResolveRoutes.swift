import Foundation
import HTTPTypes
import IMCore
import IMServerContracts
import Vapor

/// 通知富化解析 HTTP 请求体。
public struct PushNotificationResolveHTTPRequest: Content, Sendable {
    public let roomID: String
    public let messageID: String

    public init(roomID: String, messageID: String) {
        self.roomID = roomID
        self.messageID = messageID
    }
}

/// 面向 iOS `NotificationServiceExtension` 的锁屏安全通知展示富化路由。
///
/// 采用绑定在活跃设备推送端点上的最小权限 `pullSecret` 鉴权（`Authorization: Bearer <pullSecret>` + `X-IM-Device-ID`），
/// 无需在设备锁屏期间解锁主账号刷新令牌，也绝不授予发送、撤销或会话列表枚举权限。
public struct VaporPushNotificationResolveRoutes: Sendable {
    public static let path = "/api/push-notifications/resolve"

    private let authenticator: any PushNotificationPullAuthenticating
    private let resolver: any PushNotificationContentResolving
    private let now: @Sendable () -> Date

    public init(
        authenticator: any PushNotificationPullAuthenticating,
        resolver: any PushNotificationContentResolving,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.authenticator = authenticator
        self.resolver = resolver
        self.now = now
    }

    public func register(on routes: RoutesBuilder) {
        routes.post("api", "push-notifications", "resolve") { request async -> Response in
            var response: Response
            do {
                let currentNow = now()
                guard let pullSecret = request.headers.bearerAuthorization?.token,
                      let rawDeviceID = request.headers[.deviceID],
                      let deviceID = try? DeviceID(rawDeviceID)
                else {
                    throw PushNotificationResolveError.unauthenticated
                }
                let actorUserID = try await authenticator.authenticateNotificationPull(
                    deviceID: deviceID,
                    pullSecret: pullSecret,
                    now: currentNow
                )
                let body = try await request.content.decode(PushNotificationResolveHTTPRequest.self)
                guard let roomUUID = UUID(uuidString: body.roomID),
                      let messageUUID = UUID(uuidString: body.messageID)
                else {
                    throw PushNotificationResolveError.invalidRequest
                }
                let resolved = try await resolver.resolve(
                    actorUserID: actorUserID,
                    request: .init(roomID: RoomID(uuid: roomUUID), messageID: MessageID(uuid: messageUUID)),
                    now: currentNow
                )
                response = Response(status: .ok)
                try response.content.encode(resolved, as: .json)
            } catch {
                response = Self.errorResponse(error)
            }
            response.headers[.cacheControl] = "no-store"
            response.headers[.pragma] = "no-cache"
            return response
        }
    }

    private static func errorResponse(_ error: any Error) -> Response {
        let status: HTTPResponse.Status
        let code: String
        switch error {
        case PushNotificationResolveError.unauthenticated:
            status = .unauthorized
            code = "unauthenticated"
        case PushNotificationResolveError.forbidden:
            status = .forbidden
            code = "forbidden"
        case PushNotificationResolveError.notFound:
            status = .notFound
            code = "not_found"
        case PushNotificationResolveError.invalidRequest, is DecodingError:
            status = .badRequest
            code = "invalid_request"
        case let abort as any AbortError where [400, 401, 403, 404, 413, 415].contains(abort.status.code):
            status = abort.status
            code = "request_rejected"
        default:
            status = .serviceUnavailable
            code = "unavailable"
        }
        return Response(
            status: status,
            headers: [
                .contentType: "application/json",
                .cacheControl: "no-store",
                .pragma: "no-cache",
            ],
            body: .init(string: "{\"code\":\"\(code)\"}")
        )
    }
}
