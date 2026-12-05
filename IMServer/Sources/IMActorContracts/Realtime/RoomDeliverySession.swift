import Foundation

/// One delivery generation for a physical Host/Gateway pair. Room grants bind
/// to it; transport authentication alone cannot reopen a retired generation.
public struct RoomDeliverySession: Codable, Hashable, Sendable {
    public let host: ActorHostIdentity
    public let gateway: GatewayRealtimeIdentity
    public let generation: UInt64
    public init(host: ActorHostIdentity, gateway: GatewayRealtimeIdentity, generation: UInt64) {
        self.host = host; self.gateway = gateway; self.generation = generation
    }
    public func validate() throws {
        guard generation > 0, !host.hostID.rawValue.isEmpty,
              host.hostID.rawValue.utf8.count <= 128,
              !gateway.nodeID.isEmpty, gateway.nodeID.utf8.count <= 128,
              !gateway.serviceID.isEmpty, gateway.serviceID.utf8.count <= 128 else {
            throw ActorContractError.invalidConfiguration("room delivery session")
        }
    }
}

public struct RoomDeliverySessionPulse: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case open, retire }
    public let session: RoomDeliverySession
    public let kind: Kind
    public let sequence: UInt64
    public init(session: RoomDeliverySession, kind: Kind, sequence: UInt64) {
        self.session = session; self.kind = kind; self.sequence = sequence
    }
}

public enum RoomDeliverySessionResult: String, Codable, Sendable {
    case accepted, resetRequired, stale
}
