import IMServerApplication
import IMServerContracts
import Foundation
import HTTPTypes
import IMCore
import Vapor

public struct VaporProfilePresentationBatchRoutes: Sendable {
    private let authenticator: any GatewayAuthenticator
    private let service: ResourceProfilePresentationService
    public init(authenticator: any GatewayAuthenticator, service: ResourceProfilePresentationService) {
        self.authenticator = authenticator; self.service = service
    }
    public func register(on routes: RoutesBuilder) {
        routes.post("api", "profile-presentations", "batch") { request async throws -> Response in
            let identity = try await request.authenticatedAccountIdentity(using: authenticator)
            do {
                let input = try await request.content.decode(ProfilePresentationBatchRequest.self, using: ServerJSON.makeDecoder())
                let value = try await service.read(input, actorUserID: identity.userID, deviceID: identity.deviceID)
                var headers = HTTPFields()
                headers[.contentType] = "application/json"; headers[.cacheControl] = "no-store"
                return .init(status: .ok, headers: headers, body: .init(data: try ServerJSON.encode(value)))
            } catch is DecodingError { throw Abort(.badRequest)
            } catch is ResourceValidationError { throw Abort(.badRequest)
            } catch ProfileViewReadError.invalidRequest { throw Abort(.badRequest)
            } catch MediaStoreError.downloadNotAuthorized { throw Abort(.forbidden)
            } catch ResourceProviderError.throttled {
                var headers = HTTPFields(); headers[.retryAfter] = "1"
                throw Abort(.tooManyRequests, headers: headers)
            } catch { throw Abort(.serviceUnavailable) }
        }
    }
}
