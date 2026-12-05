import Foundation
import IMCore

enum ContactsRoute: Hashable {
    case requests
    case groups
    case addFriend
    case contact(UserID)
}
