import IMServerContracts
import IMServerApplication
import Foundation
import Vapor
import HTTPTypes

/// 转发工作重放请求体。
///
/// - Parameters:
///   - operationID: 幂等 ID。
///   - shardID: 分片 ID。
///   - kind: 重放类型。
///   - exportID: 导出 ID。
///   - ordinal: 分批序号（可选）。
///   - reason: 重放原因。
public struct ForwardWorkReplayHTTPRequest: Content, Sendable {
    public let operationID: UUID
    public let shardID: String
    public let kind: ForwardWorkReplayKind
    public let exportID: UUID
    public let ordinal: Int?
    public let reason: DurableWorkReplayReason
    public init(operationID: UUID, shardID: String, kind: ForwardWorkReplayKind, exportID: UUID,
                ordinal: Int? = nil, reason: DurableWorkReplayReason) {
        self.operationID = operationID; self.shardID = shardID; self.kind = kind
        self.exportID = exportID; self.ordinal = ordinal; self.reason = reason
    }
}

/// 仅在独立 loopback operator 进程注册的重放路由。
public struct VaporForwardWorkOperatorReplayRoutes: Sendable {
    private let authenticator: OperatorReplayBearerAuthenticator
    private let service: ForwardWorkOperatorReplayService
    /// 初始化。
    ///
    /// - Parameters:
    ///   - authenticator: 操作员鉴权器。
    ///   - service: 重放服务。
    public init(authenticator: OperatorReplayBearerAuthenticator, service: ForwardWorkOperatorReplayService) {
        self.authenticator = authenticator; self.service = service
    }

    /// 挂载 `POST /internal/api/forward-work/replay`。
    public func register(on routes: RoutesBuilder) {
        routes.post("internal", "api", "forward-work", "replay") { request async throws -> Response in
            guard authenticator.isAuthorized(bearerToken: request.headers.bearerAuthorization?.token) else { throw Abort(.unauthorized) }
            let input = try await request.content.decode(ForwardWorkReplayHTTPRequest.self)
            let command: ForwardWorkReplayCommand
            do {
                command = try .init(operationID: input.operationID, shardID: input.shardID, kind: input.kind,
                    exportID: input.exportID, ordinal: input.ordinal, reason: input.reason)
            } catch { throw Abort(.badRequest) }
            let result: DurableWorkReplayResult
            do { result = try await service.replay(command)
            } catch ForwardWorkReplayError.invalidTarget { throw Abort(.badRequest)
            } catch ForwardWorkReplayError.unknownShard { throw Abort(.notFound)
            } catch ForwardWorkReplayError.targetUnavailable { throw Abort(.notFound)
            } catch ForwardWorkReplayError.ownerChanged { throw Abort(.conflict)
            } catch ForwardWorkReplayError.idempotencyConflict { throw Abort(.conflict)
            } catch { throw Abort(.serviceUnavailable) }
            let data = try ServerJSON.encode(DurableWorkReplayHTTPResponse(result))
            var headers = HTTPFields()
            headers[.contentType] = "application/json"
            headers[.cacheControl] = "no-store"
            headers[.pragma] = "no-cache"
            return .init(status: .ok, headers: headers, body: .init(data: data))
        }
    }
}
