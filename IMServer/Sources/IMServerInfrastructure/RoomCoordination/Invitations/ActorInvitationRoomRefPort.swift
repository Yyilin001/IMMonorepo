import IMServerApplication
import IMActorContracts
import IMActorRuntime

public extension ActorInvitationRoomPort {
/// 服务能力携带持久化控制授权许可。普通用户操作仍须确认
/// 已认证的操作者身份，并执行房间检查。
    init(directory: RoomCoreCommands) {
        self.init(query: { query, deadline in
            let principal: RoomClientPrincipal
            switch query {
            case .preflightCreation, .reservedObservation, .reservedSubmissionResponse: principal = .service
            case .active, .pending, .resolvedPreview: principal = .user(query.actorUserID)
            }
            return try await invitationResponse(directory.call(
                .invitationQuery(query), principal: principal, deadline: deadline))
        })
    }
}

private func invitationResponse(_ response: RoomResponse) throws -> RoomInvitationResult {
    guard case .invitation(let value) = response else { throw RoomCallFailure.outcomeUnknown }
    guard case .failure(let failure) = value else { return value }
    switch failure {
    case .invalidSecret, .invalidLink, .invalidPreview, .invalidGroupJoinRequest:
        throw try failure.toValidationError()
    case .directoryConflict, .ownerResultMismatch:
        throw try failure.toDirectoryError()
    default:
        throw try failure.toServiceError()
    }
}
