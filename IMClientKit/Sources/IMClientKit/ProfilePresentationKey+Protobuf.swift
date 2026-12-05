import IMCore

extension IMProfilePresentationKey {
    init(_ key: ProfileViewLookupKey) {
        self.init()
        userID = key.userID.rawValue
        switch key.context {
        case .relationship: context = .relationship(true)
        case .directConversation: context = .directConversation(true)
        case .room(let room): context = .roomID(room.rawValue)
        case .groupJoinReview(let room): context = .groupJoinReviewRoomID(room.rawValue)
        }
    }
}
