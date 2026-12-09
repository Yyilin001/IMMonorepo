import IMServerContracts
import Foundation
import HTTPTypes
import IMCore
import Vapor

public struct VaporDirectRoomOperationRoutes:Sendable {
    private let authenticator:any GatewayAuthenticator
    private let store:any DirectRoomOperationHandling
    private let now:@Sendable ()->Date
    public init(authenticator:any GatewayAuthenticator,store:any DirectRoomOperationHandling,now:@escaping @Sendable ()->Date=Date.init) { self.authenticator=authenticator;self.store=store;self.now=now }
    public func register(on routes:RoutesBuilder) {
        routes.on(.post,"api","direct-room-operations","submit",maxBodySize:"4kb") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            let command:DirectRoomOperationCommand=try await decode(request)
            guard actor.userID==command.actorUserID else { throw Abort(.forbidden,headers:[.cacheControl:"no-store"]) }
            return try await respond { try await store.submit(command,now:now(),deadline:ContinuousClock.now.advanced(by:.seconds(10))) }
        }
        routes.on(.post,"api","direct-room-operations","operations","recover",maxBodySize:"4kb") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            let recovery:DirectRoomOperationRecoveryRequest=try await decode(request)
            guard actor.userID==recovery.identity.accountID else { throw Abort(.forbidden,headers:[.cacheControl:"no-store"]) }
            return try await respond { try await store.recover(recovery,now:now(),deadline:ContinuousClock.now.advanced(by:.seconds(10))) }
        }
    }
    private func decode<T:Decodable>(_ request:Request) async throws -> T {
        do { return try await request.content.decode(T.self,using:ServerJSON.makeDecoder()) }
        catch { throw Abort(.badRequest,headers:[.cacheControl:"no-store"]) }
    }
    private func encoded<T:Encodable>(_ value:T,status:HTTPResponse.Status = .ok,headers:HTTPFields=[.cacheControl:"no-store",.contentType:"application/json"]) throws -> Response {
        .init(status:status,headers:headers,body:.init(data:try ServerJSON.encode(value)))
    }
    private func respond(_ operation:@Sendable () async throws -> DirectRoomOperationResult) async throws -> Response {
        do {
            let result=try await operation()
            var headers:HTTPFields=[.cacheControl:"no-store",.contentType:"application/json"]
            var status:HTTPResponse.Status = .ok
            if case .deferred(let hint)=result {
                status=hint.reason == .rateLimited ? .tooManyRequests:.serviceUnavailable
                if let ms=hint.retryAfterMilliseconds { headers[.retryAfter]=String((ms+999)/1000) }
            }
            return try encoded(result,status:status,headers:headers)
        } catch is CancellationError {
            // Cancellation is transport lifetime, not a new domain outcome.
            throw CancellationError()
        } catch { throw Abort(.serviceUnavailable,headers:[.cacheControl:"no-store"]) }
    }
}
