import Foundation

enum AccountRoute: Hashable {
    case favorites
    case resources
    case favoriteDetail(UUID)
    case privacy
    case deviceSessions
    case accountSecurity
    case settings
}
