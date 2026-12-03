import Foundation
import IMV2Core

public enum V2FavoriteStoreError: Error { case invalid, unavailable, changed, deleted, tooLarge, corrupt }
public protocol V2AccountFavoriteStore: Sendable {
    func create(account: UserID, id: UUID, source: V2FavoriteSource) async throws -> V2FavoriteSnapshot
    func remove(account: UserID, id: UUID) async throws
    func read(account: UserID, id: UUID) async throws -> V2FavoriteSnapshot
    func page(account: UserID, before: V2FavoriteCursor?, limit: Int) async throws -> V2FavoritePage
}
