import Foundation
import IMCore

/// Sent only through the fixed-placement bootstrap port, never an unknown RoomRef.
public struct ProvenGroupBootstrap: Codable, Equatable, Sendable {
    public let intent: GroupCreationIntent
    public let placement: ActorGroupCreationIntentWire
    public init(intent: GroupCreationIntent, placement: ActorGroupCreationIntentWire) {
        self.intent = intent; self.placement = placement
    }
}
