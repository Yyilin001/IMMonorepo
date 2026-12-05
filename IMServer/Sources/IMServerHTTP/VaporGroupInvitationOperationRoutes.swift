import IMServerApplication
import IMServerContracts
import Foundation
import HTTPTypes
import IMCore
import Vapor

public struct VaporGroupInvitationOperationRoutes: Sendable {
    private let authenticator:any GatewayAuthenticator
    private let coordinator:any GroupInvitationOperationHandling
    public init(authenticator:any GatewayAuthenticator,coordinator:any GroupInvitationOperationHandling) { self.authenticator=authenticator;self.coordinator=coordinator }
    public func register(on routes:RoutesBuilder) {
        routes.get("api","rooms",":roomID","invitation-operations","baseline") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            guard let raw=request.parameters.get("roomID"),let id=UUID(uuidString:raw) else { throw Abort(.badRequest) }
            do { return try encodedOperationResponse(await coordinator.operationBaseline(roomID:.init(uuid:id),actorUserID:actor.userID,deadline:deadline())) }
            catch GroupInvitationServiceError.permissionDenied { throw Abort(.forbidden,headers:[.cacheControl:"no-store"]) }
            catch is CancellationError { throw CancellationError() }
            catch { throw Abort(.serviceUnavailable,headers:[.cacheControl:"no-store"]) }
        }
        routes.on(.post,"api","rooms",":roomID","invitation-operations","admissions",maxBodySize:"8kb") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            let input:GroupInvitationAdmissionRequest=try await decodeOperationInput(request)
            try authorize(request,actor:actor.userID,intent:input.intent)
            do { return try encodedOperationResponse(await coordinator.admitOperation(input,deadline:deadline())) }
            catch is CancellationError { throw CancellationError() }
            catch { throw Abort(.serviceUnavailable,headers:[.cacheControl:"no-store"]) }
        }
        routes.on(.post,"api","rooms",":roomID","invitation-operations","submit",maxBodySize:"8kb") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            let input:GroupInvitationSubmission=try await decodeOperationInput(request)
            try authorize(request,actor:actor.userID,intent:input.command.intent)
            return try await respondOperation { try await coordinator.submitOperation(input,deadline:deadline()) }
        }
        routes.on(.post,"api","rooms",":roomID","invitation-operations","operations","recover",maxBodySize:"8kb") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            let input:GroupInvitationRecoveryRequest=try await decodeOperationInput(request)
            try authorize(request,actor:actor.userID,intent:input.intent)
            return try await respondOperation { try await coordinator.recoverOperation(input,deadline:deadline()) }
        }
    }
    private func deadline() -> ContinuousClock.Instant { ContinuousClock.now.advanced(by:.seconds(15)) }
    private func authorize(_ request:Request,actor:UserID,intent:GroupInvitationOperationIntent) throws {
        guard let raw=request.parameters.get("roomID"),let id=UUID(uuidString:raw),intent.roomID == RoomID(uuid:id),actor == intent.identity.accountID else { throw Abort(.forbidden,headers:[.cacheControl:"no-store"]) }
    }
}
