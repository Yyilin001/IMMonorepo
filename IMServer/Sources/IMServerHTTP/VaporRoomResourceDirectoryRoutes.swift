import Foundation
import HTTPTypes
import IMCore
import IMServerApplication
import IMServerContracts
import Vapor

public struct VaporRoomResourceDirectoryRoutes: Sendable {
    private let authenticator: any GatewayAuthenticator
    private let service: RoomResourceDirectoryService
    public init(authenticator: any GatewayAuthenticator, service: RoomResourceDirectoryService) {
        self.authenticator = authenticator; self.service = service
    }
    public func register(on routes: RoutesBuilder) {
        routes.post("api", "rooms", ":roomID", "resources", "query") { request async throws -> Response in
            let actor = try await request.authenticatedAccountIdentity(using: authenticator)
            guard let raw = request.parameters.get("roomID"), let roomID = try? RoomID(raw), roomID.uuidValue != nil else { throw Abort(.badRequest) }
            do {
                let query = try await request.content.decode(RoomResourceQuery.self, using: ServerJSON.makeDecoder())
                let page = try await service.list(roomID: roomID, actorUserID: actor.userID, query: query)
                var headers = HTTPFields()
                headers[.contentType] = "application/json"; headers[.cacheControl] = "no-store"; headers[.pragma] = "no-cache"
                return .init(status: .ok, headers: headers, body: .init(data: try ServerJSON.encode(page)))
            } catch is DecodingError { throw Abort(.badRequest)
            } catch is ResourceValidationError { throw Abort(.badRequest)
            } catch ResourceDirectoryError.invalidCursor { throw Abort(.badRequest)
            } catch ResourceDirectoryError.notVisible { throw Abort(.notFound)
            } catch { throw Abort(.serviceUnavailable) }
        }
    }
}
