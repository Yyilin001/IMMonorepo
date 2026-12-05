import Foundation
import IMCore

public enum FavoriteStoreError: Error { case invalid, unavailable, changed, deleted, tooLarge, corrupt }
public protocol AccountFavoriteStore: Sendable {
    func create(account: UserID, id: UUID, source: FavoriteSource) async throws -> FavoriteSnapshot
    func remove(account: UserID, id: UUID) async throws
    func read(account: UserID, id: UUID) async throws -> FavoriteSnapshot
    func page(account: UserID, before: FavoriteCursor?, limit: Int) async throws -> FavoritePage
}
