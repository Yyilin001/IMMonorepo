import Foundation
import IMCore

extension IMProfilePresentationKey {
    init(_ key: ProfileViewLookupKey) {
        self.init()
        userID = key.userID.wireBytes ?? Data()
        switch key.context {
        case .relationship: context = .relationship(true)
        case .directConversation: context = .directConversation(true)
        case .room(let room): context = .roomID(room.wireBytes ?? Data())
        case .groupJoinReview(let room): context = .groupJoinReviewRoomID(room.wireBytes ?? Data())
        }
    }
}
