import Synchronization
import IMActorContracts

/// Bound to the native peer lifecycle, shared by room and socket projections.
/// Retirement is irreversible; reopening requires a successor generation.
public final class RoomDeliverySessionGate: Sendable {
    public let session: RoomDeliverySession
    public let serviceID: String
    private let retired = Mutex(false)
    public init(session: RoomDeliverySession, serviceID: String) {
        self.session = session; self.serviceID = serviceID
    }
    public func isReady() -> Bool { retired.withLock { !$0 } }
    public func retire() { retired.withLock { $0 = true } }
}
