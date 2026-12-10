import IMCore

extension IMProfilePresentationKey {
    func domain() throws -> ProfileViewLookupKey {
        do {
            return try AuthorPresentationWireCodec.decode(key: self)
        } catch {
            throw GatewaySessionError.unsupportedCommand
        }
    }
}
