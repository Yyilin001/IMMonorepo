import IMServerApplication
import IMServerContracts
import Foundation
import HTTPTypes
import IMCore
import Vapor

public struct VaporMessageModerationRoutes:Sendable {
    private let authenticator:any GatewayAuthenticator
    private let rooms:any MessageModerationOperationHandling
    public init(authenticator:any GatewayAuthenticator,rooms:any MessageModerationOperationHandling) { self.authenticator=authenticator;self.rooms=rooms }
    public func register(on routes:RoutesBuilder) {
        routes.get("api","rooms",":roomID","messages",":messageID","moderation-baseline") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            guard let raw=request.parameters.get("roomID"),let room=UUID(uuidString:raw),let messageRaw=request.parameters.get("messageID"),let message=UUID(uuidString:messageRaw) else {throw Abort(.badRequest,headers:[.cacheControl:"no-store"])}
            do {return try encodedOperationResponse(await rooms.messageModerationBaseline(.init(roomID:.init(uuid:room),actorUserID:actor.userID,messageID:.init(uuid:message))),status:.ok)}
            catch ModerationStoreError.actorNotAuthorized {throw Abort(.forbidden,headers:[.cacheControl:"no-store"])}
            catch is CancellationError { throw CancellationError() }
            catch {throw Abort(.serviceUnavailable,headers:[.cacheControl:"no-store"])}
        }

        routes.on(.post,"api","rooms",":roomID","message-moderation-operations","admissions",maxBodySize:"4kb") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            let input:MessageModerationIntent=try await decodeOperationInput(request)
            try authorize(request,actor:actor.userID,identity:try input.identity)
            guard input.messageID.uuidValue != nil else { throw Abort(.badRequest,headers:[.cacheControl:"no-store"]) }
            do { return try encodedOperationResponse(await rooms.admitMessageModeration(input),status:.ok) }
            catch is CancellationError { throw CancellationError() }
            catch { throw Abort(.serviceUnavailable,headers:[.cacheControl:"no-store"]) }
        }
        routes.on(.post,"api","rooms",":roomID","message-moderation-operations","submit",maxBodySize:"4kb") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            let input:MessageModerationCommand=try await decodeOperationInput(request)
            try authorize(request,actor:actor.userID,identity:try input.identity)
            guard input.intent.messageID.uuidValue != nil else { throw Abort(.badRequest,headers:[.cacheControl:"no-store"]) }
            return try await respondOperation { try await rooms.submitMessageModeration(input) }
        }
        routes.on(.post,"api","rooms",":roomID","message-moderation-operations","operations","recover",maxBodySize:"4kb") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            let input:MessageModerationRecoveryRequest=try await decodeOperationInput(request)
            try authorize(request,actor:actor.userID,identity:try input.intent.identity)
            return try await respondOperation { try await rooms.recoverMessageModeration(input) }
        }
    }
    private func authorize(_ request:Request,actor:UserID,identity:OperationIdentity) throws {
        guard let raw=request.parameters.get("roomID"),let uuid=UUID(uuidString:raw),case .room(let room)=identity.scope,
            room==RoomID(uuid:uuid),actor==identity.accountID,UUID(uuidString:identity.operation.rawOperationID) != nil else { throw Abort(.forbidden,headers:[.cacheControl:"no-store"]) }
    }
}
