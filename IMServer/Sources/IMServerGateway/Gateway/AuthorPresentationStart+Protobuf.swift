import IMCore

extension IMAuthorPresentationStart {
    func domain() throws -> AuthorPresentationStart {
        guard messageRoomIds.count <= AuthorPresentationStart.maximumMessageRooms else {
            throw GatewaySessionError.unsupportedCommand
        }
        return try AuthorPresentationWireCodec.decode(start: self)
    }
}
