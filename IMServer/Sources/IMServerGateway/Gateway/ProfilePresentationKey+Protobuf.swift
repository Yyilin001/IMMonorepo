import IMCore

extension IMProfilePresentationKey {
    func domain() throws -> ProfileViewLookupKey {
        let user = try UserID(userID)
        guard user.uuidValue != nil else { throw GatewaySessionError.unsupportedCommand }
        let scope: ProfileViewContext
        switch context {
        case .relationship(true): scope = .relationship
        case .directConversation(true): scope = .directConversation
        case .roomID(let value):
            let room = try RoomID(value)
            guard room.uuidValue != nil else { throw GatewaySessionError.unsupportedCommand }
            scope = .room(room)
        case .groupJoinReviewRoomID(let value):
            let room = try RoomID(value)
            guard room.uuidValue != nil else { throw GatewaySessionError.unsupportedCommand }
            scope = .groupJoinReview(room)
        default: throw GatewaySessionError.unsupportedCommand
        }
        return .init(userID: user, context: scope)
    }
}
