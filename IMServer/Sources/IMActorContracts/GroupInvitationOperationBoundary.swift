import IMCore

public struct GroupInvitationOperationBaselineQuery: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let actorUserID: UserID
    public init(roomID: RoomID, actorUserID: UserID) { self.roomID = roomID; self.actorUserID = actorUserID }
}
/// Only the authenticated account coordinator can supply a globally reserved
/// join slot. The public HTTP payload has no field for this authority.
public struct GroupInvitationExecutionRequest: Codable, Equatable, Sendable {
    public let command: GroupInvitationOperationCommand
    public let quotaIntent: ActorGroupJoinQuotaIntentWire?
    public init(command: GroupInvitationOperationCommand, quotaIntent: ActorGroupJoinQuotaIntentWire? = nil) {
        self.command = command; self.quotaIntent = quotaIntent
    }
}
