import IMServerContracts
import NIOCore

// Parse the authenticated HTTP edge address before deriving its opaque key.
extension AccountEdgeClientAddress {
    public init(_ value: String) throws {
        guard (1 ... 45).contains(value.utf8.count),
              (try? SocketAddress(ipAddress: value, port: 0)) != nil
        else { throw AccountEdgeClientRateLimitError.invalidAddress }
        self.init(validatedAddress: value)
    }
}
