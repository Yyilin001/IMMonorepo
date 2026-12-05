import IMServerContracts
import Foundation
import HTTPTypes
import IMCore
import Vapor

public struct VaporMembershipOperationRoutes:Sendable {
    private let authenticator:any GatewayAuthenticator
    private let rooms:any MembershipOperationHandling
    public init(authenticator:any GatewayAuthenticator,rooms:any MembershipOperationHandling) { self.authenticator=authenticator;self.rooms=rooms }
    public func register(on routes:RoutesBuilder) {
        routes.on(.post,"api","rooms",":roomID","membership","admissions",maxBodySize:"4kb") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            let input:MembershipIntent=try await decodeOperationInput(request)
            try authorize(request,actor:actor.userID,identity:input.identity)
            guard input.targetUserID.uuidValue != nil else { throw Abort(.badRequest,headers:[.cacheControl:"no-store"]) }
            do { return try encodedOperationResponse(await rooms.admitMembershipOperation(input),status:.ok) }
            catch is CancellationError { throw CancellationError() }
            catch { throw Abort(.serviceUnavailable,headers:[.cacheControl:"no-store"]) }
        }
        routes.on(.post,"api","rooms",":roomID","membership","submit",maxBodySize:"4kb") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            let input:MembershipOperationCommand=try await decodeOperationInput(request)
            try authorize(request,actor:actor.userID,identity:input.identity)
            guard input.intent.targetUserID.uuidValue != nil else { throw Abort(.badRequest,headers:[.cacheControl:"no-store"]) }
            return try await respondOperation { try await rooms.submitMembershipOperation(input) }
        }
        routes.on(.post,"api","rooms",":roomID","membership","operations","recover",maxBodySize:"4kb") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            let input:MembershipRecoveryRequest=try await decodeOperationInput(request)
            try authorize(request,actor:actor.userID,identity:input.identity)
            return try await respondOperation { try await rooms.recoverMembershipOperation(input) }
        }
    }
    private func authorize(_ request:Request,actor:UserID,identity:OperationIdentity) throws {
        guard let raw=request.parameters.get("roomID"),let uuid=UUID(uuidString:raw),case .room(let room)=identity.scope,
            room==RoomID(uuid:uuid),actor==identity.accountID,UUID(uuidString:identity.operation.rawOperationID) != nil else { throw Abort(.forbidden,headers:[.cacheControl:"no-store"]) }
    }
}
