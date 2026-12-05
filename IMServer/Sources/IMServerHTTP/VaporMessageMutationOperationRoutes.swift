import IMServerContracts
import Foundation
import HTTPTypes
import IMCore
import Vapor

public struct VaporMessageMutationOperationRoutes:Sendable {
    private let authenticator:any GatewayAuthenticator
    private let messages:any MessageMutationOperationHandling
    public init(authenticator:any GatewayAuthenticator,messages:any MessageMutationOperationHandling) { self.authenticator=authenticator;self.messages=messages }
    public func register(on routes:RoutesBuilder) {
        routes.on(.post,"api","rooms",":roomID","message-mutations","edit",maxBodySize:"1mb") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            let command:MessageEditOperationCommand=try await decodeOperationInput(request)
            try authorize(request,actor:actor.userID,identity:command.identity)
            return try await respondOperation { try await messages.editOperation(command) }
        }
        routes.on(.post,"api","rooms",":roomID","message-mutations","withdraw",maxBodySize:"4kb") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            let command:MessageWithdrawalOperationCommand=try await decodeOperationInput(request)
            try authorize(request,actor:actor.userID,identity:command.identity)
            return try await respondOperation { try await messages.withdrawOperation(command) }
        }
        routes.on(.post,"api","rooms",":roomID","message-mutations","operations","recover",maxBodySize:"4kb") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            let input:MessageMutationRecoveryRequest=try await decodeOperationInput(request)
            try authorize(request,actor:actor.userID,identity:input.identity)
            return try await respondOperation { try await messages.recoverMutation(input) }
        }
    }
    private func authorize(_ request:Request,actor:UserID,identity:OperationIdentity) throws {
        guard let raw=request.parameters.get("roomID"),let uuid=UUID(uuidString:raw),
            case .message(let room,_)=identity.scope,room==RoomID(uuid:uuid),actor==identity.accountID else { throw Abort(.forbidden,headers:[.cacheControl:"no-store"]) }
    }
}
