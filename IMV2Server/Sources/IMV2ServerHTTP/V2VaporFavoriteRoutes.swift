import Foundation
import HTTPTypes
import IMV2Core
import IMV2ServerContracts
import Vapor

public struct V2VaporFavoriteRoutes: Sendable {
    private let authenticator: any V2GatewayAuthenticator
    private let store: any V2AccountFavoriteStore
    public init(authenticator: any V2GatewayAuthenticator, store: any V2AccountFavoriteStore) {
        self.authenticator = authenticator
        self.store = store
    }

    public func register(on routes: RoutesBuilder) {
        let favorites = routes.grouped("v2", "me", "favorites")
        favorites.on(.put, ":id", maxBodySize: "4kb") { request async throws -> Response in
            let actor = try await request.v2AuthenticatedAccountIdentity(using: authenticator)
            let source: V2FavoriteSource = try await v2DecodeOperationInput(request)
            return try await respond { try v2EncodedOperationResponse(await store.create(account: actor.userID, id: identifier(request), source: source)) }
        }
        favorites.get(":id") { request async throws -> Response in
            let actor = try await request.v2AuthenticatedAccountIdentity(using: authenticator)
            return try await respond { try v2EncodedOperationResponse(await store.read(account: actor.userID, id: identifier(request))) }
        }
        favorites.delete(":id") { request async throws -> Response in
            let actor = try await request.v2AuthenticatedAccountIdentity(using: authenticator)
            return try await respond {
                try await store.remove(account: actor.userID, id: identifier(request))
                return .init(status: .noContent, headers: [.cacheControl: "no-store"])
            }
        }
        favorites.get { request async throws -> Response in
            let actor = try await request.v2AuthenticatedAccountIdentity(using: authenticator)
            let ms = request.query[String.self, at: "beforeMS"], id = request.query[String.self, at: "beforeID"]
            let cursor: V2FavoriteCursor?
            switch (ms, id) {
            case (nil, nil): cursor = nil
            case let (ms?, id?):
                guard let millis = Int64(ms), millis >= 0, let uuid = UUID(uuidString: id) else { throw Abort(.badRequest, headers: [.cacheControl: "no-store"]) }
                cursor = .init(savedAtMS: millis, id: uuid)
            default: throw Abort(.badRequest, headers: [.cacheControl: "no-store"])
            }
            let raw = request.query[String.self, at: "limit"] ?? "50"
            guard let size = Int(raw), (1...100).contains(size) else { throw Abort(.badRequest, headers: [.cacheControl: "no-store"]) }
            return try await respond { try v2EncodedOperationResponse(await store.page(account: actor.userID, before: cursor, limit: size)) }
        }
    }

    private func identifier(_ request: Request) throws -> UUID {
        guard let raw = request.parameters.get("id"), let id = UUID(uuidString: raw) else { throw Abort(.badRequest, headers: [.cacheControl: "no-store"]) }
        return id
    }
    private func respond(_ operation: () async throws -> Response) async throws -> Response {
        do { return try await operation() }
        catch V2FavoriteStoreError.invalid { throw Abort(.badRequest, headers: [.cacheControl: "no-store"]) }
        catch V2FavoriteStoreError.unavailable { throw Abort(.notFound, headers: [.cacheControl: "no-store"]) }
        catch V2FavoriteStoreError.tooLarge { throw Abort(.contentTooLarge, headers: [.cacheControl: "no-store"]) }
        catch V2FavoriteStoreError.changed { throw Abort(.conflict, headers: [.cacheControl: "no-store"]) }
        catch V2FavoriteStoreError.deleted { throw Abort(.gone, headers: [.cacheControl: "no-store"]) }
    }
}
