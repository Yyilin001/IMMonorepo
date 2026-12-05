import IMCore
import IMActorContracts

struct GatewayJournalReadyAuthorization: Sendable {
    let highWatermark: UInt64
    let permit: @Sendable (@Sendable () -> Void) -> Bool
}

/// Primary authentication-source control state; its version is independent of
/// the user's durable sync cursor and must never be substituted for a sync H.
public struct GatewayJournalUserBaselineProof: Sendable {
    public let source: RealtimeJournalSource
    public let fence: RealtimeJournalProjectionFence
    public let userID: UserID
    public let controlVersion: UInt64
    public init(source: RealtimeJournalSource, fence: RealtimeJournalProjectionFence,
                userID: UserID, controlVersion: UInt64) {
        self.source = source; self.fence = fence; self.userID = userID; self.controlVersion = controlVersion
    }
}
