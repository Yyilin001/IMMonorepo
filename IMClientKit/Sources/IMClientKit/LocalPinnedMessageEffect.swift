import Crypto
import Foundation
import IMCore

/// 本地置顶消息变更效果。
///
/// 置顶顺序来自房间日志外层；正文携带序号时必须与外层一致。
struct LocalPinnedMessageEffect {
    /// 来源事件标识。
    let sourceEventID: EventID
    /// 目标房间。
    let roomID: RoomID
    /// 被置顶或取消置顶的消息。
    let messageID: MessageID
    /// 变更后的置顶状态。
    let isPinned: Bool
    /// 服务端事件时间戳（毫秒）。
    let updatedAtMilliseconds: Int64
    /// 已验证的来源房间序号。
    let roomSequence: Int64
    /// 由房间、消息、置顶状态、更新时间与发起者计算的规范摘要。
    let digest: Data

    /// 从同步记录解码置顶效果。
    ///
    /// 给出期望房间序号时，该序号会覆盖载荷中缺失的序号；
    /// 载荷自带序号时必须与期望值一致。
    ///
    /// - Parameters:
    ///   - record: 置顶变更类型的同步记录。
    ///   - expectedRoomSequence: 期望的房间序号。
    ///   - expectedRoomID: 期望的房间。
    /// - Throws: 载荷无法解码、事件类型不符、字段越界，或与期望值不一致时抛出
    ///   ``ClientProjectionError/invalidMessagePayload``。
    init(record: ClientSyncRecord, expectedRoomSequence: UInt64? = nil, expectedRoomID: RoomID? = nil) throws {
        do {
            guard record.projectionKind == "group_capability" else {
                throw ClientProjectionError.invalidMessagePayload
            }
            let envelope = try ClientWirePayloadDecoder.decodeRoomPayload(record.payload)
            guard case .pinnedMessageChanged(let wire)? = envelope.kind,
                  wire.serverCreatedAtMs >= 0
            else { throw ClientProjectionError.invalidMessagePayload }
            let wireSeq: Int64?
            if wire.hasRoomSequence {
                guard let parsed = Int64(exactly: wire.roomSequence), parsed > 0 else {
                    throw ClientProjectionError.invalidMessagePayload
                }
                wireSeq = parsed
            } else {
                wireSeq = nil
            }
            if let expectedRoomSequence, let sequence = wireSeq {
                guard UInt64(sequence) == expectedRoomSequence else {
                    throw ClientProjectionError.invalidMessagePayload
                }
            }
            sourceEventID = record.sourceEventID
            roomID = try RoomID(wireBytes: wire.roomID)
            guard expectedRoomID == nil || expectedRoomID == roomID else {
                throw ClientProjectionError.invalidMessagePayload
            }
            messageID = try MessageID(wireBytes: wire.messageID)
            isPinned = wire.isPinned
            updatedAtMilliseconds = wire.serverCreatedAtMs
            let actor = wire.hasActorUserID ? try UserID(wireBytes: wire.actorUserID) : nil
            if let expectedRoomSequence {
                guard expectedRoomSequence > 0, let source = Int64(exactly: expectedRoomSequence) else {
                    throw ClientProjectionError.invalidMessagePayload
                }
                roomSequence = source
            } else {
                guard let sequence = wireSeq else {
                    throw ClientProjectionError.invalidMessagePayload
                }
                roomSequence = sequence
            }
            struct Canonical: Encodable {
                let version = 1
                let room: String; let message: String; let isPinned: Bool
                let updatedAt: Int64; let actor: String?
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            digest = Data(SHA256.hash(data: try encoder.encode(Canonical(
                room: roomID.rawValue, message: messageID.rawValue, isPinned: isPinned,
                updatedAt: updatedAtMilliseconds, actor: actor?.rawValue
            ))))
        } catch { throw ClientProjectionError.invalidMessagePayload }
    }
}
