import IMServerApplication
import IMServerContracts
import Foundation
import HTTPTypes
import IMCore
import Vapor

public struct VaporForwardPlanRoutes:Sendable {
    private let authenticator:any GatewayAuthenticator
    private let service:ForwardPlanService
    public init(authenticator:any GatewayAuthenticator,service:ForwardPlanService) { self.authenticator=authenticator;self.service=service }
    public func register(on routes:RoutesBuilder) {
        routes.on(.post,"api","forward-plans","submit",maxBodySize:"64kb") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            let command:ForwardPlanOperationCommand=try await decodeOperationInput(request)
            guard actor.userID==command.actorUserID else { throw Abort(.forbidden,headers:[.cacheControl:"no-store"]) }
            return try await respondOperation { try await service.submit(command) }
        }
        routes.on(.post,"api","forward-plans","operations","recover",maxBodySize:"64kb") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            let input:ForwardPlanRecoveryRequest=try await decodeOperationInput(request)
            guard actor.userID==input.command.actorUserID else { throw Abort(.forbidden,headers:[.cacheControl:"no-store"]) }
            return try await respondOperation { try await service.recover(input) }
        }
    }
}
