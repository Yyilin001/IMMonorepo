import Foundation
import IMCore

/// 会话列表展示未读所需的本设备已读水位读取能力。
///
/// 只回答"我已经读到哪个房间序号"，不回答未读本身：未读数的权威在服务端房间状态，
/// 本地水位唯一的用途是在等待服务端确认期间把计数**变小**。
public protocol ClientRoomReadWatermarkReading: Sendable {
    /// 批量读取若干房间的有效已读水位。
    ///
    /// - Parameter roomIDs: 目标房间，调用方需传入有界集合。
    /// - Returns: 有水位记录的房间到水位的映射。
    /// - Throws: 本地读取失败。
    func roomReadWatermarks(roomIDs: [RoomID]) async throws -> [RoomID: UInt64]
}

extension GRDBLocalSyncStore: ClientRoomReadWatermarkReading {}

/// 服务端快照记录其他人发送且未撤回的消息数。回执提交期间，本地已读水位
/// 给出剩余消息数的上限，完整落库的区间再按实际消息数收紧。
public enum ClientConversationUnread {
    /// 计算展示用未读数。
    ///
    /// - Parameters:
    ///   - serverUnread: 服务端房间状态给出的未读数。
    ///   - head: 房间日志头。
    ///   - localWatermark: 本设备已读水位；未知时为 `nil`。
    ///   - latestOwnMessage: 已知本人消息在剩余区间内时，至少排除这一条。
    /// - Returns: 展示用未读数。
    public static func displayedUnread(serverUnread: UInt64, head: UInt64, localWatermark: UInt64?,
                                       latestOwnMessage: UInt64 = 0) -> UInt64 {
        let watermark = localWatermark ?? 0
        guard head > watermark else { return 0 }
        let remaining = head - watermark - (latestOwnMessage > watermark && latestOwnMessage <= head ? 1 : 0)
        return min(serverUnread, remaining)
    }
}

/// 会话列表中的一行未读展示数据：服务端值加上本设备已读水位。
public struct ClientConversationUnreadRow: Equatable, Sendable {
    /// 房间标识。
    public let roomID: RoomID
    /// 房间日志头。
    public let head: UInt64
    /// 服务端未读数，权威值。
    public let serverUnreadCount: UInt64
    /// 本设备有效已读水位；未同步到时为空。
    public let localReadWatermark: UInt64?
    /// 展示用未读数。
    public let displayedUnread: UInt64

    /// 保存一行未读展示数据。
    ///
    /// - Parameters:
    ///   - roomID: 房间标识。
    ///   - head: 房间日志头。
    ///   - serverUnreadCount: 服务端未读数。
    ///   - localReadWatermark: 本设备有效已读水位。
    ///   - displayedUnread: 展示用未读数。
    public init(roomID: RoomID, head: UInt64, serverUnreadCount: UInt64, localReadWatermark: UInt64?, displayedUnread: UInt64) {
        self.roomID = roomID
        self.head = head
        self.serverUnreadCount = serverUnreadCount
        self.localReadWatermark = localReadWatermark
        self.displayedUnread = displayedUnread
    }
}
