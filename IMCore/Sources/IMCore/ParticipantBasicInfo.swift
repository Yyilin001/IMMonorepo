import Foundation

/// 时间线/实时投递中按用户去重的展示信息。
///
/// 消息只携带发送者标识；同一页或同一批次的参与者信息只出现一次。
/// 头像只保存资源标识，不包含 URL、授权或字节内容。
public struct ParticipantBasicInfo: Codable, Hashable, Sendable {
    public let userID: UserID
    public let roomID: RoomID
    public let displayName: String
    public let avatar: ResourceKey?
    public let revision: UInt64

    public init(userID: UserID, roomID: RoomID, displayName: String,
                avatar: ResourceKey? = nil, revision: UInt64) {
        self.userID = userID
        self.roomID = roomID
        self.displayName = displayName
        self.avatar = avatar
        self.revision = revision
    }
}
