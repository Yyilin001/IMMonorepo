import IMServerApplication
import IMServerContracts
import Foundation
import IMCore
import Vapor
import HTTPTypes

public struct VaporResourceRoutes: Sendable {
    private let authenticator: any GatewayAuthenticator
    private let service: ResourceService
    public init(authenticator: any GatewayAuthenticator, service: ResourceService) {
        self.authenticator = authenticator; self.service = service
    }
    public func register(on routes: RoutesBuilder) {
        routes.get("api", "resource-capabilities") { request async throws -> Response in
            _ = try await request.authenticatedAccountIdentity(using: authenticator)
            var headers = HTTPFields()
            headers[.contentType] = "application/json"; headers[.cacheControl] = "no-store"
            return .init(status: .ok, headers: headers, body: .init(data: try ServerJSON.encode(service.capabilities())))
        }
        routes.on(.post, "api", "resource-uploads", "previews", maxBodySize: "512kb") { request async throws -> Response in
            try await respond(request, ResourcePreviewSubmission.self) { input, identity in
                try await service.previews(input, actor: identity.userID, device: identity.deviceID)
            }
        }
        routes.on(.post, "api", "resource-uploads", maxBodySize: "16kb") { request async throws -> Response in
            try await respond(request, ResourceUploadRequest.self) { input, identity in
                try await service.create(input, actor: identity.userID, device: identity.deviceID)
            }
        }
        routes.post("api", "resource-uploads", "status") { request async throws -> Response in
            try await respond(request, ResourceUploadLocator.self) { input, identity in
                try await service.status(input, actor: identity.userID, device: identity.deviceID)
            }
        }
        routes.post("api", "resource-uploads", "targets") { request async throws -> Response in
            try await respond(request, ResourceUploadTargetsRequest.self) { input, identity in
                try await service.targets(input, actor: identity.userID, device: identity.deviceID)
            }
        }
        routes.post("api", "resource-uploads", "finalize") { request async throws -> Response in
            try await respond(request, ResourceUploadFinalizeRequest.self) { input, identity in
                try await service.finalize(input, actor: identity.userID, device: identity.deviceID)
            }
        }
        routes.post("api", "resource-uploads", "cancel") { request async throws -> Response in
            try await respond(request, ResourceUploadCancelRequest.self) { input, identity in
                try await service.cancel(input, actor: identity.userID, device: identity.deviceID)
            }
        }
    }
    private func respond<Input: Decodable & Sendable, Output: Encodable & Sendable>(_ request: Request, _ type: Input.Type,
        body: @Sendable (Input, AuthenticatedConnection) async throws -> Output) async throws -> Response {
        let identity = try await request.authenticatedAccountIdentity(using: authenticator)
        do {
            let input = try await request.content.decode(Input.self, using: ServerJSON.makeDecoder())
            let result = try await body(input, identity)
            var headers = HTTPFields()
            headers[.contentType] = "application/json"
            headers[.cacheControl] = "no-store"
            headers[.pragma] = "no-cache"
            return .init(status: .ok, headers: headers, body: .init(data: try ServerJSON.encode(result)))
        } catch is DecodingError { throw Abort(.badRequest)
        } catch is ResourceValidationError { throw Abort(.badRequest)
        } catch MediaStoreError.idempotencyConflict { throw Abort(.conflict)
        } catch is MediaStoreError { throw Abort(.notFound)
        } catch ResourceProviderError.preconditionFailed { throw Abort(.conflict)
        } catch ResourceProviderError.integrityMismatch { throw Abort(.unprocessableContent)
        } catch ResourceProviderError.unsupportedCapability { throw Abort(.unprocessableContent)
        } catch ResourceProviderError.throttled(let retryAfter) {
            let seconds = Int(min(900, max(1, retryAfter.isFinite ? retryAfter.rounded(.up) : 1)))
            throw Abort(.tooManyRequests, headers: [.retryAfter: String(seconds)])
        } catch { throw Abort(.serviceUnavailable) }
    }
}
