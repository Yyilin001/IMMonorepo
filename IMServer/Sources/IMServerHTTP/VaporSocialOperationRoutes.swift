import IMServerContracts
import Foundation
import HTTPTypes
import IMCore
import Vapor

public struct VaporSocialOperationRoutes:Sendable {
    private let authenticator:any GatewayAuthenticator
    private let store:any SocialOperationHandling
    private let now:@Sendable ()->Date
    public init(authenticator:any GatewayAuthenticator,store:any SocialOperationHandling,now:@escaping @Sendable ()->Date=Date.init) { self.authenticator=authenticator;self.store=store;self.now=now }
    public func register(on routes:RoutesBuilder) {
        routes.get("api","social","targets",":targetUserID","baseline") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            guard let raw=request.parameters.get("targetUserID"),let uuid=UUID(uuidString:raw),actor.userID != UserID(uuid:uuid) else { throw Abort(.badRequest,headers:[.cacheControl:"no-store"]) }
            do { return try encodedOperationResponse(await store.loadSocialOperationSnapshot(actorUserID:actor.userID,targetUserID:.init(uuid:uuid))) }
            catch HTTPOperationError.actorInactive { throw Abort(.forbidden,headers:[.cacheControl:"no-store"]) }
            catch is CancellationError { throw CancellationError() }
            catch { throw Abort(.serviceUnavailable,headers:[.cacheControl:"no-store"]) }
        }
        routes.on(.post,"api","social","operations","submit",maxBodySize:"4kb") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            let command:SocialOperationCommand=try await decodeOperationInput(request)
            guard actor.userID==command.actorUserID else { throw Abort(.forbidden,headers:[.cacheControl:"no-store"]) }
            return try await respondOperation { try await store.submitSocialOperation(command) }
        }
        routes.on(.post,"api","social","operations","recover",maxBodySize:"4kb") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            let recovery:SocialOperationRecoveryRequest=try await decodeOperationInput(request)
            guard actor.userID==recovery.identity.accountID else { throw Abort(.forbidden,headers:[.cacheControl:"no-store"]) }
            return try await respondOperation { try await store.recoverSocialOperation(recovery,now:now()) }
        }
    }
}
