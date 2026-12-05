import IMServerContracts
import Foundation
import HTTPTypes
import IMCore
import Vapor

public struct VaporGroupCreationOperationRoutes: Sendable {
    private let authenticator: any GatewayAuthenticator
    private let store: any GroupCreationOperationHandling
    public init(authenticator: any GatewayAuthenticator, store: any GroupCreationOperationHandling) { self.authenticator = authenticator; self.store = store }
    public func register(on routes: RoutesBuilder) {
        routes.on(.post,"api","group-creation-operations","begin",maxBodySize:"4kb") { request async throws -> Response in
            let intent: GroupCreationIntent = try await decodeOperationInput(request)
            try await authorize(request, intent: intent)
            return try await respondOperation { try await store.begin(intent, now: Date()) }
        }
        routes.on(.post,"api","group-creation-operations","append",maxBodySize:"32kb") { request async throws -> Response in
            let input: GroupCreationAppendRequest = try await decodeOperationInput(request)
            try await authorize(request, intent: input.intent)
            return try await respondOperation { try await store.append(input, now: Date()) }
        }
        routes.on(.post,"api","group-creation-operations","finalize",maxBodySize:"4kb") { request async throws -> Response in
            let intent: GroupCreationIntent = try await decodeOperationInput(request)
            try await authorize(request, intent: intent)
            return try await respondOperation { try await store.finalize(intent, now: Date(), deadline: ContinuousClock.now.advanced(by: .seconds(12))) }
        }
        routes.on(.post,"api","group-creation-operations","operations","recover",maxBodySize:"4kb") { request async throws -> Response in
            let input: GroupCreationRecoveryRequest = try await decodeOperationInput(request)
            try await authorize(request, intent: input.intent)
            return try await respondOperation { try await store.recover(input, now: Date()) }
        }
    }
    private func authorize(_ request: Request, intent: GroupCreationIntent) async throws {
        let actor = try await request.authenticatedAccountIdentity(using: authenticator)
        guard actor.userID == intent.identity.accountID else { throw Abort(.forbidden,headers:[.cacheControl:"no-store"]) }
    }
}
