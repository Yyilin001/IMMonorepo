import Foundation
import IMCore

/// 按账号枚举全部有效推送端点的能力。
public protocol AccountPushEndpointListing: Sendable {
    /// 读取指定账号当前全部未撤销、未过期、未停用的设备推送端点。
    func activeEndpoints(for userID: UserID, now: Date) async throws -> [PushDeviceEndpoint]
    /// 按代次栅栏停用失效端点。
    func disable(_ endpoint: PushDeviceEndpoint, now: Date) async throws
}

/// 面向 iOS `NotificationServiceExtension` 锁屏富化拉取的最小权限设备鉴权能力。
public protocol PushNotificationPullAuthenticating: Sendable {
    /// 校验设备的专用通知拉取密钥与会话/账号有效状态，返回所属账号标识。
    func authenticateNotificationPull(
        deviceID: DeviceID,
        pullSecret: String,
        now: Date
    ) async throws -> UserID
}

/// 通知富化解析请求。
public struct PushNotificationResolveRequest: Equatable, Sendable {
    public let roomID: RoomID
    public let messageID: MessageID

    public init(roomID: RoomID, messageID: MessageID) {
        self.roomID = roomID
        self.messageID = messageID
    }
}

/// 已鉴权接收者可见的通知展示内容。
public struct ResolvedPushNotificationContent: Codable, Equatable, Sendable {
    /// 会话类型（`direct` 或 `group`）。
    public let roomKind: RoomKind
    /// 通知主标题（私聊为发送者备注/昵称，群聊为群名称）。
    public let title: String
    /// 通知副标题（群聊为发送者群昵称/备注/昵称，私聊为空）。
    public let subtitle: String?
    /// 已裁剪且满足可见性校验的消息摘要（含撤回/媒体占位/提及前缀）。
    public let body: String
    /// 该消息是否已撤回或被屏蔽。
    public let isWithdrawn: Bool
    /// 当前会话是否处于静音期（供客户端扩展按需降噪）。
    public let isRoomMuted: Bool
    /// 接收者当前全账号未静音、未归档会话的未读消息总数（供客户端扩展精确刷新系统应用角标）。
    public let badgeCount: Int?

    public init(
        roomKind: RoomKind,
        title: String,
        subtitle: String?,
        body: String,
        isWithdrawn: Bool,
        isRoomMuted: Bool,
        badgeCount: Int? = nil
    ) {
        self.roomKind = roomKind
        self.title = title
        self.subtitle = subtitle
        self.body = body
        self.isWithdrawn = isWithdrawn
        self.isRoomMuted = isRoomMuted
        self.badgeCount = badgeCount.map { max(0, $0) }
    }
}

/// 通知内容解析错误。
public enum PushNotificationResolveError: Error, Equatable, Sendable {
    case unauthenticated
    case forbidden
    case notFound
    case invalidRequest
    case unavailable
}

/// 通知富化内容解析服务边界。
public protocol PushNotificationContentResolving: Sendable {
    func resolve(
        actorUserID: UserID,
        request: PushNotificationResolveRequest,
        now: Date
    ) async throws -> ResolvedPushNotificationContent
}
