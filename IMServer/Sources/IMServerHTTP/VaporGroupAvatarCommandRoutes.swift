import IMServerApplication
import IMServerContracts
import Foundation
import HTTPTypes
import IMCore
import Vapor

public struct VaporGroupAvatarCommandRoutes: Sendable {
    private let authenticator: any GatewayAuthenticator
    private let service: ResourceGroupAvatarCommandService
    public init(authenticator: any GatewayAuthenticator, service: ResourceGroupAvatarCommandService) {
        self.authenticator = authenticator; self.service = service
    }
    public func register(on routes: RoutesBuilder) {
        routes.on(.post, "api", "rooms", ":roomID", "avatar", maxBodySize: "8kb") { request async throws -> Response in
            let identity = try await request.authenticatedAccountIdentity(using: authenticator)
            guard let raw = request.parameters.get("roomID"), let room = UUID(uuidString: raw) else { throw Abort(.badRequest) }
            // Middleware/test transports can have collected the body under a larger
            // limit already. Enforce this endpoint's bound on that path as well.
            guard let bytes = try await request.body.collect() else { throw Abort(.badRequest) }
            guard bytes.count <= 8 * 1_024 else { throw Abort(.contentTooLarge) }
            let command: GroupAvatarCommand
            do { command = try await request.content.decode(GroupAvatarCommand.self, using: ServerJSON.makeDecoder()) }
            catch let error as any AbortError where error.status == .contentTooLarge { throw error }
            catch { throw Abort(.badRequest) }
            guard command.roomID.uuidValue == room else { throw Abort(.badRequest) }
            var headers = HTTPFields()
            headers[.contentType] = "application/json"; headers[.cacheControl] = "no-store"
            do {
                let value = try await service.execute(command, actorUserID: identity.userID, deviceID: identity.deviceID)
                let status: HTTPResponse.Status
                switch value.outcome {
                case .committed: status = .ok
                case .revisionConflict, .idempotencyConflict: status = .conflict
                case .resourceUnavailable: status = .unprocessableContent
                case .forbidden: status = .forbidden
                }
                return .init(status: status, headers: headers, body: .init(data: try ServerJSON.encode(value)))
            } catch GroupCapabilitiesStoreError.operationClosed { throw Abort(.gone, headers: headers)
            } catch MediaStoreError.uploadNotAuthorized { throw Abort(.forbidden, headers: headers)
            } catch ResourceProviderError.throttled(let retryAfter) {
                headers[.retryAfter] = String(Int(min(60, max(1, retryAfter.isFinite ? retryAfter : 1)).rounded(.up)))
                throw Abort(.tooManyRequests, headers: headers)
            } catch { throw Abort(.serviceUnavailable, headers: headers) }
        }
    }
}
