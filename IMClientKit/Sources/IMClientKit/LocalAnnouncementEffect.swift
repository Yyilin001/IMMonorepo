import Crypto
import Foundation
import IMCore

/// 本地公告变更效果。
///
/// 公告修订负责为自身取值排序；来源位置由房间日志外层提供，
/// 正文重复携带序号时必须与外层一致。
struct LocalAnnouncementEffect {
    /// 来源事件标识。
    let sourceEventID: EventID
    /// 目标房间。
    let roomID: RoomID
    /// 公告修订。
    let revision: Int64
    /// 公告正文。
    let body: String
    /// 服务端事件时间戳（毫秒）。
    let updatedAtMilliseconds: Int64
    /// 已验证的来源房间序号。
    let roomSequence: Int64
    /// 由房间、修订、正文、更新时间与发起者计算的规范摘要。
    let digest: Data

    /// 从同步记录解码公告效果。
    ///
    /// - Parameters:
    ///   - record: 公告变更类型的同步记录。
    ///   - expectedRoomSequence: 期望的房间序号；给出且载荷含序号时必须一致。
    ///   - expectedRoomID: 期望的房间；给出时必须与载荷一致。
    /// - Throws: 载荷无法解码、事件类型不符、修订或时间戳越界、正文超长，
    ///   或与期望值不一致时抛出 ``ClientProjectionError/invalidMessagePayload``。
    init(record: ClientSyncRecord, expectedRoomSequence: UInt64? = nil, expectedRoomID: RoomID? = nil) throws {
        do {
            guard record.projectionKind == "group_capability" else {
                throw ClientProjectionError.invalidMessagePayload
            }
            let envelope = try ClientWirePayloadDecoder.decodeRoomPayload(record.payload)
            guard case .announcementChanged(let wire)? = envelope.kind,
                  let revSigned = Int64(exactly: wire.revision), revSigned > 0,
                  wire.serverCreatedAtMs >= 0,
                  wire.body.utf8.count <= GroupAnnouncementCommand.maximumUTF8Bytes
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
            revision = revSigned
            body = wire.body
            updatedAtMilliseconds = wire.serverCreatedAtMs
            let actor = wire.hasActorUserID ? try UserID(wireBytes: wire.actorUserID) : nil
            guard let sequence = wireSeq ?? expectedRoomSequence.flatMap(Int64.init(exactly:)), sequence > 0
            else { throw ClientProjectionError.invalidMessagePayload }
            roomSequence = sequence
            struct Canonical: Encodable {
                let version = 1
                let room: String; let revision: Int64; let body: String
                let updatedAt: Int64; let actor: String?
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            digest = Data(SHA256.hash(data: try encoder.encode(Canonical(
                room: roomID.rawValue, revision: revision, body: body,
                updatedAt: updatedAtMilliseconds, actor: actor?.rawValue
            ))))
        } catch { throw ClientProjectionError.invalidMessagePayload }
    }
}
