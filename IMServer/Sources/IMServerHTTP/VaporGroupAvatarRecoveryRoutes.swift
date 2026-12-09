import IMServerApplication
import IMServerContracts
import Foundation
import HTTPTypes
import IMCore
import Vapor

public struct VaporGroupAvatarRecoveryRoutes: Sendable {
    private let authenticator: any GatewayAuthenticator
    private let service: ResourceGroupAvatarCommandService
    public init(authenticator: any GatewayAuthenticator, service: ResourceGroupAvatarCommandService) {
        self.authenticator = authenticator; self.service = service
    }
    public func register(on routes: RoutesBuilder) {
        routes.on(.post, "api", "rooms", ":roomID", "avatar", "recovery", maxBodySize: "8kb") { request async throws -> Response in
            let identity = try await request.authenticatedAccountIdentity(using: authenticator)
            guard let raw = request.parameters.get("roomID"), let room = UUID(uuidString: raw),
                  let bytes = try await request.body.collect() else { throw Abort(.badRequest) }
            guard bytes.count <= 8 * 1_024 else { throw Abort(.contentTooLarge) }
            let value: GroupAvatarRecoveryRequest
            do { value = try await request.content.decode(GroupAvatarRecoveryRequest.self, using: ServerJSON.makeDecoder()) }
            catch { throw Abort(.badRequest) }
            guard value.command.roomID.uuidValue == room else { throw Abort(.badRequest) }
            var headers: HTTPFields = [.contentType: "application/json", .cacheControl: "no-store"]
            do {
                let response = try await service.recover(value, actorUserID: identity.userID, deviceID: identity.deviceID)
                return .init(status: .ok, headers: headers, body: .init(data: try ServerJSON.encode(response)))
            } catch MediaStoreError.uploadNotAuthorized { throw Abort(.forbidden, headers: headers)
            } catch ResourceProviderError.throttled(let retryAfter) {
                headers[.retryAfter] = String(Int(min(60, max(1, retryAfter.isFinite ? retryAfter : 1)).rounded(.up)))
                throw Abort(.tooManyRequests, headers: headers)
            } catch { throw Abort(.serviceUnavailable, headers: headers) }
        }
    }
}
