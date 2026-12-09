import IMServerApplication
import IMServerContracts
import Foundation
import IMCore
import Vapor
import HTTPTypes

public struct VaporResourceImportRoutes:Sendable {
    let authenticator:any GatewayAuthenticator
    let service:ResourceImportService
    public init(authenticator:any GatewayAuthenticator,service:ResourceImportService) {self.authenticator=authenticator;self.service=service}
    public func register(on routes:RoutesBuilder) {
        routes.post("api","resource-imports") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            let value=try await request.content.decode(ResourceImportRequest.self,using:ServerJSON.makeDecoder())
            return try await respond { try await service.create(value,actor:actor.userID,device:actor.deviceID) }
        }
        routes.post("api","resource-imports","status") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            let value=try await request.content.decode(ResourceImportLocator.self,using:ServerJSON.makeDecoder())
            return try await respond { try await service.status(value,actor:actor.userID,device:actor.deviceID) }
        }
        routes.post("api","resource-imports","cancel") { request async throws -> Response in
            let actor=try await request.authenticatedAccountIdentity(using:authenticator)
            let value=try await request.content.decode(ResourceImportLocator.self,using:ServerJSON.makeDecoder())
            return try await respond { try await service.cancel(value,actor:actor.userID,device:actor.deviceID) }
        }
    }
    private func respond(_ body:@Sendable () async throws -> ResourceImportStatus) async throws -> Response {
        do {
            let value=try await body();var headers=HTTPFields()
            headers[.contentType]="application/json";headers[.cacheControl]="no-store";headers[.pragma]="no-cache"
            return .init(status:.ok,headers:headers,body:.init(data:try ServerJSON.encode(value)))
        } catch MediaStoreError.idempotencyConflict {throw Abort(.conflict)
        } catch is MediaStoreError {throw Abort(.notFound)
        } catch ResourceProviderError.preconditionFailed {throw Abort(.conflict)
        } catch ResourceProviderError.notFound {throw Abort(.notFound)
        } catch {throw Abort(.serviceUnavailable)}
    }
}
