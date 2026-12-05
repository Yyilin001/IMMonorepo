import Foundation
import IMClientKit
import Observation

/// Owns the loading/loaded/failed state and retry attempt for a favorite detail
/// page. The View no longer duplicates observation state locally.
@MainActor
@Observable
final class FavoriteDetailPageModel {
    enum State {
        case loading
        case loaded(LocalFavorite?)
        case failed
    }

    private(set) var state: State = .loading
    private(set) var attempt = 0

    func retry() {
        attempt += 1
    }

    func observe(id: UUID, store: ConversationListStore) async {
        state = .loading
        do {
            try await store.observeFavorite(id: id) { [weak self] item in
                self?.state = item.map { .loaded($0) } ?? .loaded(nil)
            }
        } catch is CancellationError {
        } catch {
            state = .failed
        }
    }
}
