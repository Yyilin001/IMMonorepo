import IMCore

/// 账户 HTTP 的领域契约。旧服务与基于 Actor 的控制域协调者
/// 保持相同的公开邀请结果。
public protocol GroupInvitationHandling: Sendable {
    func activeInvites(roomID: RoomID, actorUserID: UserID) async throws -> [GroupInviteLink]
    func preview(secret: GroupInviteSecret, applicantUserID: UserID) async throws -> GroupInvitePreview?
    func pendingRequests(roomID: RoomID, reviewerUserID: UserID, cursor: String?, pageSize: Int) async throws -> GroupJoinRequestPage
}
