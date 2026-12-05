import IMServerContracts
import Foundation
import HTTPTypes
import IMCore
import Vapor

public struct VaporAccountPreferenceOperationRoutes:Sendable {
    private let authenticator:any GatewayAuthenticator
    private let store:any AccountPreferenceOperationHandling
    private let now:@Sendable ()->Date
    public init(authenticator:any GatewayAuthenticator,store:any AccountPreferenceOperationHandling,now:@escaping @Sendable ()->Date=Date.init) { self.authenticator=authenticator;self.store=store;self.now=now }
    public func register(on routes:RoutesBuilder) {
        routes.get("api","account-preferences",":kind","baseline") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            guard let raw=request.parameters.get("kind"),let kind=OperationKind(rawValue:raw),[.strangerMessagePreference,.userAddPreference,.readReceiptPreference,.liveActivityPreference].contains(kind) else { throw Abort(.badRequest,headers:[.cacheControl:"no-store"]) }
            do { return try encodedOperationResponse(await store.loadAccountPreferenceSnapshot(ownerUserID:actor.userID,kind:kind)) }
            catch HTTPOperationError.actorInactive { throw Abort(.forbidden,headers:[.cacheControl:"no-store"]) }
            catch is CancellationError { throw CancellationError() }
            catch { throw Abort(.serviceUnavailable,headers:[.cacheControl:"no-store"]) }
        }
        routes.on(.post,"api","account-preferences","operations","submit",maxBodySize:"4kb") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            let command:AccountPreferenceCommand=try await decodeOperationInput(request)
            guard actor.userID==command.identity.accountID else { throw Abort(.forbidden,headers:[.cacheControl:"no-store"]) }
            return try await respondOperation { try await store.submit(command,now:now()) }
        }
        routes.on(.post,"api","account-preferences","operations","recover",maxBodySize:"4kb") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            let recovery:AccountPreferenceRecoveryRequest=try await decodeOperationInput(request)
            guard actor.userID==recovery.identity.accountID else { throw Abort(.forbidden,headers:[.cacheControl:"no-store"]) }
            return try await respondOperation { try await store.recover(recovery,now:now()) }
        }
    }
}
