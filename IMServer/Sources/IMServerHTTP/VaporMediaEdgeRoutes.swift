import IMServerApplication
import IMServerContracts
import Foundation
import IMCore
import Vapor
import HTTPTypes

/// 媒体边缘下载查询适配器。
///
/// 该端点仅负责协议层适配，媒体访问权限最终由 `MediaEdgeHTTPHandler` 决定。
/// 不存在或无权限统一返回 404，避免区分“未找到”和“无权访问”。
public struct VaporMediaEdgeRoutes: Sendable {
    private let authenticator: any GatewayAuthenticator
    private let handler: MediaEdgeHTTPHandler

    /// 初始化路由。
    ///
    /// - Parameters:
    ///   - authenticator: 鉴权来源。
    ///   - handler: 媒体边缘业务处理器。
    public init(authenticator: any GatewayAuthenticator, handler: MediaEdgeHTTPHandler) {
        self.authenticator = authenticator
        self.handler = handler
    }

    /// 挂载 `GET /api/resource-downloads/{mediaID}`。
    public func register(on routes: RoutesBuilder) {
        routes.get("api", "resource-downloads", ":mediaID") { request async throws -> Response in
            let identity = try await authenticate(request)
            guard let rawMediaID = request.parameters.get("mediaID") else {
                throw Abort(.badRequest)
            }
            let target: MediaDownloadTargetEnvelope
            do {
                target = try await handler.downloadTarget(
                    actorUserID: identity.userID,
                    deviceID: identity.deviceID,
                    rawMediaID: rawMediaID,
                    rawRoomID: request.query[String.self, at: "room_id"],
                    rawMessageID: request.query[String.self, at: "message_id"],
                    rawImageSize: request.query[String.self, at: "image_size"],
                    rawFavoriteID: request.query[String.self, at: "favorite_id"],
                    rangeStart: request.query[String.self, at: "range_start"],
                    rangeEnd: request.query[String.self, at: "range_end"],
                    rangeGeneration: request.query[String.self, at: "range_generation"],
                    manifestDigest: request.query[String.self, at: "manifest_digest"]
                )
            } catch let error as MediaEdgeHTTPHandlerError {
                switch error {
                case .invalidMediaID, .invalidMessageLocation:
                    throw Abort(.badRequest)
                case .invalidProviderTarget, .messageOwnerUnavailable:
                    throw Abort(.serviceUnavailable)
                }
            } catch ResourceProviderError.preconditionFailed {
                throw Abort(.preconditionFailed)
            } catch ResourceProviderError.unsupportedCapability {
                throw Abort(.unprocessableContent)
            } catch ResourceProviderError.notFound {
                throw Abort(.notFound)
            } catch ResourceProviderError.throttled(let delay) {
                throw Abort(.tooManyRequests, headers: [.retryAfter: String(Int(min(900, max(1, delay.isFinite ? delay.rounded(.up) : 1))))])
            } catch is MediaStoreError {
                // 不要区分对象不存在与已认证调用方不再有权访问该对象。
                throw Abort(.notFound)
            } catch {
                // 服务商和数据库实现故障，不得向客户端暴露详情或对象标识。
                throw Abort(.serviceUnavailable)
            }
            return try makeNoStoreJSONResponse(target)
        }
    }

    /// 鉴权上下文解析。
    private func authenticate(_ request: Request) async throws -> AuthenticatedConnection {
        try await request.authenticatedAccountIdentity(using: authenticator)
    }

    /// no-store JSON 响应，返回 `MediaDownloadTargetEnvelope`。
    private func makeNoStoreJSONResponse(_ target: MediaDownloadTargetEnvelope) throws -> Response {
        let data = try ServerJSON.encode(target)
        var headers = HTTPFields()
        headers[.contentType] = "application/json"
        headers[.cacheControl] = "no-store"
        headers[.pragma] = "no-cache"
        return .init(status: .ok, headers: headers, body: .init(data: data))
    }
}
