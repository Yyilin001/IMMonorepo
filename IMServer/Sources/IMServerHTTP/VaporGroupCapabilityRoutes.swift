import IMServerApplication
import IMServerContracts
import Foundation
import HTTPTypes
import IMCore
import Vapor

public struct VaporGroupCapabilityRoutes: Sendable {
    private let authenticator:any GatewayAuthenticator
    private let rooms:any GroupCapabilityOperationHandling
    public init(authenticator:any GatewayAuthenticator,rooms:any GroupCapabilityOperationHandling) { self.authenticator=authenticator;self.rooms=rooms }
    public func register(on routes:RoutesBuilder) {
        routes.on(.post,"api","rooms",":roomID","group-capability-operations","admissions",maxBodySize:"32kb") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            let input:GroupCapabilityIntent=try await decodeOperationInput(request)
            try authorize(request,actor:actor.userID,identity:input.identity)
            do { return try encodedOperationResponse(await rooms.admitGroupCapability(input)) }
            catch is CancellationError { throw CancellationError() }
            catch { throw Abort(.serviceUnavailable,headers:[.cacheControl:"no-store"]) }
        }
        routes.on(.post,"api","rooms",":roomID","group-capability-operations","submit",maxBodySize:"32kb") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            let input:GroupCapabilityCommand=try await decodeOperationInput(request)
            try authorize(request,actor:actor.userID,identity:input.identity)
            return try await respondOperation { try await rooms.submitGroupCapability(input) }
        }
        routes.on(.post,"api","rooms",":roomID","group-capability-operations","operations","recover",maxBodySize:"32kb") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            let input:GroupCapabilityRecoveryRequest=try await decodeOperationInput(request)
            try authorize(request,actor:actor.userID,identity:input.identity)
            return try await respondOperation { try await rooms.recoverGroupCapability(input) }
        }
        routes.get("api","rooms",":roomID","messages",":messageID","pin-baseline") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            guard let rawRoom=request.parameters.get("roomID"),let room=UUID(uuidString:rawRoom),let rawMessage=request.parameters.get("messageID"),let message=UUID(uuidString:rawMessage) else { throw Abort(.badRequest,headers:[.cacheControl:"no-store"]) }
            do { return try encodedOperationResponse(await rooms.pinnedBaseline(actorUserID:actor.userID,roomID:.init(uuid:room),messageID:.init(uuid:message))) }
            catch GroupCapabilitiesStoreError.actorNotAuthorized { throw Abort(.forbidden,headers:[.cacheControl:"no-store"]) }
            catch GroupCapabilitiesStoreError.actorNotMember { throw Abort(.forbidden,headers:[.cacheControl:"no-store"]) }
            catch GroupCapabilitiesStoreError.messageWithdrawn { throw Abort(.gone,headers:[.cacheControl:"no-store"]) }
            catch GroupCapabilitiesStoreError.messageNotFound { throw Abort(.notFound,headers:[.cacheControl:"no-store"]) }
            catch GroupCapabilitiesStoreError.roomNotFound { throw Abort(.notFound,headers:[.cacheControl:"no-store"]) }
            catch is CancellationError { throw CancellationError() }
            catch { throw Abort(.serviceUnavailable,headers:[.cacheControl:"no-store"]) }
        }
    }
    private func authorize(_ request:Request,actor:UserID,identity:OperationIdentity) throws {
        let scoped:RoomID
        switch identity.scope { case .room(let room),.message(let room,_):scoped=room;default:throw Abort(.forbidden,headers:[.cacheControl:"no-store"]) }
        guard let raw=request.parameters.get("roomID"),let uuid=UUID(uuidString:raw),scoped==RoomID(uuid:uuid),actor==identity.accountID else { throw Abort(.forbidden,headers:[.cacheControl:"no-store"]) }
    }
}
