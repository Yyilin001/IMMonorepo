import IMCore

extension IMAuthorPresentationInterests {
    func domain() throws -> AuthorPresentationInterests {
        guard keys.count <= AuthorPresentationInterests.maximumAuthors else {
            throw GatewaySessionError.unsupportedCommand
        }
        return try AuthorPresentationWireCodec.decode(interests: self)
    }
}
