import IMServerContracts
import Foundation
import IMCore

/// 陌生人消息限流策略。
public struct StrangerMessagePolicy: Equatable, Sendable {
    /// 单个窗口内允许的最大消息数。
    public let maximumMessagesPerWindow: Int
    /// 计数窗口长度。
    public let window: TimeInterval

    /// 校验并保存限流策略。
    ///
    /// - Parameters:
    ///   - maximumMessagesPerWindow: 窗口内最大消息数，需大于零。
    ///   - window: 计数窗口长度，需可表示为整秒且能编码为 PostgreSQL 时间戳。
    /// - Throws: 任一取值越界时抛出
    ///   ``DirectMessagingPolicyError/invalidLimit``。
    public init(maximumMessagesPerWindow: Int, window: TimeInterval) throws {
        guard maximumMessagesPerWindow > 0, rateLimitDurationIsRepresentable(window) else { throw DirectMessagingPolicyError.invalidLimit }
        self.maximumMessagesPerWindow = maximumMessagesPerWindow
        self.window = window
    }
}

/// 私聊策略错误。
public enum DirectMessagingPolicyError: Error, Equatable, Sendable { case invalidLimit }

/// 打开私聊房间的结果。
public enum OpenDirectRoomOutcome: Equatable, Sendable {
    /// 本次调用实际创建了房间。
    case opened(DirectRoom)
    /// 该用户对的房间已存在，返回其原有结果。
    case idempotent(DirectRoom)
    /// 同一操作标识已被不同载荷占用。
    case idempotencyConflict
    /// 准入或存储当前不可用。
    case unavailable
}

/// 设置被添加好友权限的结果。
public enum SetUserAddPermissionOutcome: Equatable, Sendable {
    /// 本次调用实际更新了权限。
    case updated(permission: UserAddPermission, updatedAt: Date)
    /// 同一操作已提交过，返回其原有结果。
    case idempotent(permission: UserAddPermission, updatedAt: Date)
    /// 同一操作标识已被不同载荷占用。
    case idempotencyConflict
}
