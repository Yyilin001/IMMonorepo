import IMServerApplication
import FluentKit
import Foundation

extension PostgresGroupInvitationControlCommandStore: GroupInvitationCommandJournal {}
extension PostgresGroupJoinQuotaStore: GroupJoinQuotaAuthority {}

extension ActorInvitationCoordinator {
    public init(controlDatabase: any Database, room: ActorInvitationRoomPort,
                operations: GroupInvitationOperationRoomPort,
                secretIssuer: GroupInviteSecretIssuer,
                policy: GroupInvitationPolicy = .standard,
                makeUUID: @escaping @Sendable () -> UUID = UUID.init,
                now: @escaping @Sendable () -> Date = Date.init) {
        self.init(commands: PostgresGroupInvitationControlCommandStore(database: controlDatabase),
            directory: PostgresGroupInviteDirectory(database: controlDatabase),
            quota: PostgresGroupJoinQuotaStore(database: controlDatabase),
            room: room, operations: operations, secretIssuer: secretIssuer,
            policy: policy, makeUUID: makeUUID, now: now)
    }
}
