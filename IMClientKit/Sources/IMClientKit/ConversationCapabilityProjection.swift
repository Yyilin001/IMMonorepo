import Foundation
import IMCore

/// 客户端侧的会话状态投影：置顶、归档与免打扰。
public struct ClientConversationState: Equatable, Sendable {
    /// 目标房间。
    public let roomID: RoomID
    /// 是否置顶。
    public let isPinned: Bool
    /// 是否归档。
    public let isArchived: Bool
    /// 免打扰截止时间；为空表示当前不处于免打扰。
    public let muteUntil: Date?
    /// 该状态的更新时间。
    public let updatedAt: Date
    public let revision: PersonalPreferenceRevision
    /// 创建会话状态投影。
    ///
    /// - Parameters:
    ///   - roomID: 目标房间。
    ///   - isPinned: 是否置顶。
    ///   - isArchived: 是否归档。
    ///   - muteUntil: 免打扰截止时间。
    ///   - updatedAt: 该状态的更新时间。
    public init(roomID: RoomID, isPinned: Bool, isArchived: Bool, muteUntil: Date?, updatedAt: Date, revision: PersonalPreferenceRevision) { self.roomID = roomID; self.isPinned = isPinned; self.isArchived = isArchived; self.muteUntil = muteUntil; self.updatedAt = updatedAt; self.revision = revision }
    /// 从本地同步记录解码会话状态。
    ///
    /// - Parameter record: 投影类型为 `conversation_state` 的同步记录。
    /// - Throws: 投影类型不符、载荷非法或时间字段为负时抛出 `invalidMessagePayload`。
    init(record: ClientSyncRecord) throws {
        guard record.projectionKind == "conversation_state" else {
            throw ClientProjectionError.invalidMessagePayload
        }
        let envelope = try ClientWirePayloadDecoder.decodePersonalPayload(record.payload)
        guard case .conversationState(let wire)? = envelope.kind,
              wire.muteUntilMs >= 0, wire.updatedAtMs >= 0,
              let parsedRevision = PersonalPreferenceRevision(rawValue: wire.revision),
              parsedRevision.rawValue > 0,
              let parsedRoomID = try? RoomID(wireBytes: wire.roomID)
        else { throw ClientProjectionError.invalidMessagePayload }
        roomID = parsedRoomID
        isPinned = wire.isPinned
        isArchived = wire.isArchived
        muteUntil = wire.muteUntilMs == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(wire.muteUntilMs) / 1_000)
        updatedAt = Date(timeIntervalSince1970: TimeInterval(wire.updatedAtMs) / 1_000)
        revision = parsedRevision
    }
}
