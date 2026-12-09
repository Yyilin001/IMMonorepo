import IMServerContracts
import Foundation
import HTTPTypes
import IMCore
import Vapor

public struct VaporReadReceiptRecoveryRoutes:Sendable {
    private let authenticator:any GatewayAuthenticator
    private let queries:any ReadReceiptRecovering
    public init(authenticator:any GatewayAuthenticator,queries:any ReadReceiptRecovering) { self.authenticator=authenticator;self.queries=queries }
    public func register(on routes:RoutesBuilder) {
        routes.on(.post,"api","rooms",":roomID","read-receipts","operations","recover",maxBodySize:"4kb") { request async throws -> Response in
            let identity = try await request.authenticatedAccountIdentity(using:authenticator)
            let noStore:HTTPFields = [.cacheControl:"no-store"]
            guard let raw = request.parameters.get("roomID"),let room = UUID(uuidString:raw) else { throw Abort(.badRequest,headers:noStore) }
            let input:ReadReceiptRecoveryRequest
            do { input = try await request.content.decode(ReadReceiptRecoveryRequest.self,using:ServerJSON.makeDecoder()) }
            catch { throw Abort(.badRequest,headers:noStore) }
            guard input.command.actorUserID == identity.userID,input.command.roomID == RoomID(uuid:room) else { throw Abort(.forbidden,headers:noStore) }
            do {
                let result = try await queries.recoverReadReceipt(input)
                return .init(status:.ok,headers:[.cacheControl:"no-store",.contentType:"application/json"],body:.init(data:try ServerJSON.encode(result)))
            } catch { throw Abort(.serviceUnavailable,headers:noStore) }
        }
    }
}
