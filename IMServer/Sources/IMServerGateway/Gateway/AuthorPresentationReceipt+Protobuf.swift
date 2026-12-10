import IMCore

extension IMAuthorPresentationReceipt {
    func domain() throws -> AuthorPresentationReceipt {
        guard (1...AuthorPresentationDelta.maximumEntries).contains(keys.count) else {
            throw GatewaySessionError.unsupportedCommand
        }
        return try AuthorPresentationWireCodec.decode(receipt: self)
    }
}
