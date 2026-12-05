import IMServerContracts
import Foundation
import HTTPTypes
import IMCore
import Vapor

public struct VaporMemberAdministrationRoutes:Sendable {
    private let authenticator:any GatewayAuthenticator
    private let rooms:any MemberAdministrationOperationHandling
    public init(authenticator:any GatewayAuthenticator,rooms:any MemberAdministrationOperationHandling) { self.authenticator=authenticator;self.rooms=rooms }
    public func register(on routes:RoutesBuilder) {
        routes.on(.post,"api","rooms",":roomID","member-administration","admissions",maxBodySize:"4kb") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            let input:MemberAdministrationIntent=try await decodeOperationInput(request)
            try authorize(request,actor:actor.userID,identity:input.identity)
            guard input.targetUserID.uuidValue != nil else { throw Abort(.badRequest,headers:[.cacheControl:"no-store"]) }
            do { return try encodedOperationResponse(await rooms.admitMemberAdministration(input),status:.ok) }
            catch is CancellationError { throw CancellationError() }
            catch { throw Abort(.serviceUnavailable,headers:[.cacheControl:"no-store"]) }
        }
        routes.on(.post,"api","rooms",":roomID","member-administration","submit",maxBodySize:"4kb") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            let input:MemberAdministrationCommand=try await decodeOperationInput(request)
            try authorize(request,actor:actor.userID,identity:input.identity)
            guard input.intent.targetUserID.uuidValue != nil else { throw Abort(.badRequest,headers:[.cacheControl:"no-store"]) }
            return try await respondOperation { try await rooms.submitMemberAdministration(input) }
        }
        routes.on(.post,"api","rooms",":roomID","member-administration","operations","recover",maxBodySize:"4kb") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            let input:MemberAdministrationRecoveryRequest=try await decodeOperationInput(request)
            try authorize(request,actor:actor.userID,identity:input.identity)
            return try await respondOperation { try await rooms.recoverMemberAdministration(input) }
        }
    }
    private func authorize(_ request:Request,actor:UserID,identity:OperationIdentity) throws {
        guard let raw=request.parameters.get("roomID"),let uuid=UUID(uuidString:raw),case .room(let room)=identity.scope,
            room==RoomID(uuid:uuid),actor==identity.accountID,UUID(uuidString:identity.operation.rawOperationID) != nil else { throw Abort(.forbidden,headers:[.cacheControl:"no-store"]) }
    }
}
