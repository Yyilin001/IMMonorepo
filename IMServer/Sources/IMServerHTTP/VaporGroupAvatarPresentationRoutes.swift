import IMServerApplication
import IMServerContracts
import Foundation
import HTTPTypes
import IMCore
import Vapor

public struct VaporGroupAvatarPresentationRoutes: Sendable {
    private let authenticator: any GatewayAuthenticator
    private let service: ResourceGroupAvatarPresentationService
    public init(authenticator: any GatewayAuthenticator, service: ResourceGroupAvatarPresentationService) {
        self.authenticator = authenticator; self.service = service
    }
    public func register(on routes: RoutesBuilder) {
        routes.get("api", "rooms", ":roomID", "avatar") { request async throws -> Response in
            let identity = try await request.authenticatedAccountIdentity(using: authenticator)
            guard let raw = request.parameters.get("roomID"), let uuid = UUID(uuidString: raw) else { throw Abort(.badRequest) }
            do {
                let value = try await service.read(roomID: .init(uuid: uuid), actorUserID: identity.userID, deviceID: identity.deviceID)
                var headers = HTTPFields()
                headers[.contentType] = "application/json"; headers[.cacheControl] = "no-store"
                return .init(status: .ok, headers: headers, body: .init(data: try JSONEncoder().encode(value)))
            } catch MediaStoreError.downloadNotAuthorized { throw Abort(.forbidden)
            } catch ResourceProviderError.throttled {
                var headers = HTTPFields(); headers[.retryAfter] = "1"; headers[.cacheControl] = "no-store"
                throw Abort(.tooManyRequests, headers: headers)
            } catch { throw Abort(.serviceUnavailable) }
        }
    }
}
