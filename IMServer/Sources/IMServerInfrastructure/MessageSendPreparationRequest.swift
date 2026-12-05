import Foundation
import IMActorContracts
import IMCore

/// Immutable room turn submitted to a physical-owner preparation collector.
/// Construction conveys no authority; each turn is validated independently by
/// its store, with the absolute original deadline retained in the handle.
public struct MessageSendPreparationRequest: Sendable {
    public let commands: [MessageSendOperationCommand]
    public let token: RoomActivationToken
    public let deadline: ContinuousClock.Instant
    public init(commands: [MessageSendOperationCommand], token: RoomActivationToken,
                deadline: ContinuousClock.Instant) {
        self.commands = commands
        self.token = token
        self.deadline = deadline
    }
}
