import Foundation

/// Native lifecycle evidence, never decoded from a request or RPC payload.
/// The Host issues it only after restoration, accepted turns, reservations and
/// executor close have actually settled. Composition must also stop its other
/// producers before releasing the Core admission.
public struct RoomHostDrainProof: Sendable {
    public let host: ActorHostIdentity
    package init(host: ActorHostIdentity) { self.host = host }
}
