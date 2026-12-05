import Foundation
import HTTPTypes
import IMCore
import IMServerContracts
import Vapor

public struct VaporFavoriteRoutes: Sendable {
    private let authenticator: any GatewayAuthenticator
    private let store: any AccountFavoriteStore
    public init(authenticator: any GatewayAuthenticator, store: any AccountFavoriteStore) {
        self.authenticator = authenticator
        self.store = store
    }

    public func register(on routes: RoutesBuilder) {
        let favorites = routes.grouped("api", "me", "favorites")
        favorites.on(.put, ":id", maxBodySize: "4kb") { request async throws -> Response in
            let actor = try await request.authenticatedAccountIdentity(using: authenticator)
            let source: FavoriteSource = try await decodeOperationInput(request)
            return try await respond { try encodedOperationResponse(await store.create(account: actor.userID, id: identifier(request), source: source)) }
        }
        favorites.get(":id") { request async throws -> Response in
            let actor = try await request.authenticatedAccountIdentity(using: authenticator)
            return try await respond { try encodedOperationResponse(await store.read(account: actor.userID, id: identifier(request))) }
        }
        favorites.delete(":id") { request async throws -> Response in
            let actor = try await request.authenticatedAccountIdentity(using: authenticator)
            return try await respond {
                try await store.remove(account: actor.userID, id: identifier(request))
                return .init(status: .noContent, headers: [.cacheControl: "no-store"])
            }
        }
        favorites.get { request async throws -> Response in
            let actor = try await request.authenticatedAccountIdentity(using: authenticator)
            let ms = request.query[String.self, at: "beforeMS"], id = request.query[String.self, at: "beforeID"]
            let cursor: FavoriteCursor?
            switch (ms, id) {
            case (nil, nil): cursor = nil
            case let (ms?, id?):
                guard let millis = Int64(ms), millis >= 0, let uuid = UUID(uuidString: id) else { throw Abort(.badRequest, headers: [.cacheControl: "no-store"]) }
                cursor = .init(savedAtMS: millis, id: uuid)
            default: throw Abort(.badRequest, headers: [.cacheControl: "no-store"])
            }
            let raw = request.query[String.self, at: "limit"] ?? "50"
            guard let size = Int(raw), (1...100).contains(size) else { throw Abort(.badRequest, headers: [.cacheControl: "no-store"]) }
            return try await respond { try encodedOperationResponse(await store.page(account: actor.userID, before: cursor, limit: size)) }
        }
    }

    private func identifier(_ request: Request) throws -> UUID {
        guard let raw = request.parameters.get("id"), let id = UUID(uuidString: raw) else { throw Abort(.badRequest, headers: [.cacheControl: "no-store"]) }
        return id
    }
    private func respond(_ operation: () async throws -> Response) async throws -> Response {
        do { return try await operation() }
        catch FavoriteStoreError.invalid { throw Abort(.badRequest, headers: [.cacheControl: "no-store"]) }
        catch FavoriteStoreError.unavailable { throw Abort(.notFound, headers: [.cacheControl: "no-store"]) }
        catch FavoriteStoreError.tooLarge { throw Abort(.contentTooLarge, headers: [.cacheControl: "no-store"]) }
        catch FavoriteStoreError.changed { throw Abort(.conflict, headers: [.cacheControl: "no-store"]) }
        catch FavoriteStoreError.deleted { throw Abort(.gone, headers: [.cacheControl: "no-store"]) }
    }
}
