import IMServerContracts
import Foundation
import HTTPTypes
import IMCore
import Vapor

public struct VaporPersonalPreferenceRecoveryRoutes: Sendable {
    private let authenticator: any GatewayAuthenticator
    private let administration: any PersonalPreferenceRecovering
    public init(authenticator: any GatewayAuthenticator, administration: any PersonalPreferenceRecovering) {
        self.authenticator = authenticator
        self.administration = administration
    }
    public func register(on routes: RoutesBuilder) {
        routes.on(.post, "api", "rooms", ":roomID", "personal-preferences", "operations", "recover", maxBodySize: "4kb")
        { request async throws -> Response in
            let identity = try await request.authenticatedAccountIdentity(using: authenticator)
            let headers: HTTPFields = [.contentType: "application/json", .cacheControl: "no-store"]
            guard let raw = request.parameters.get("roomID"), let room = UUID(uuidString: raw),
                let bytes = try await request.body.collect(), bytes.count <= 4096
            else { throw Abort(.badRequest, headers: headers) }
            let value: PersonalPreferenceRecoveryRequest
            do {
                value = try await request.content.decode(PersonalPreferenceRecoveryRequest.self, using: ServerJSON.makeDecoder())
            } catch { throw Abort(.badRequest, headers: headers) }
            guard value.roomID.uuidValue == room else { throw Abort(.badRequest, headers: headers) }
            guard value.identity.accountID == identity.userID else { throw Abort(.forbidden, headers: headers) }
            do {
                let result = try await administration.recoverPersonalPreference(
                    actorUserID: identity.userID, request: value)
                return .init(status: .ok, headers: headers, body: .init(data: try ServerJSON.encode(result)))
            } catch { throw Abort(.serviceUnavailable, headers: headers) }
        }
    }
}
