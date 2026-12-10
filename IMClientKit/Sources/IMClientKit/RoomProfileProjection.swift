import Foundation
import IMCore

/// 精简的群身份信息与本设备观察到的最新成员修订。
///
/// 个人发现事件只保存房间身份，不把完整成员名册复制进个人同步历史。
public struct ClientRoomProfileProjection: Equatable, Sendable {
    /// 来源事件标识。
    public let sourceEventID: EventID
    /// 目标房间。
    public let roomID: RoomID
    /// 房间标题，已去除首尾空白。
    public let title: String
    /// 群主用户。
    public let ownerUserID: UserID
    /// 房间容量等级。
    public let capacityClass: GroupCapacityClass

    /// 成员修订。
    public let membershipRevision: UInt64
    /// 房间创建时刻。
    public let createdAt: Date

    /// 保存房间资料投影。
    ///
    /// - Parameters:
    ///   - sourceEventID: 来源事件标识。
    ///   - roomID: 目标房间。
    ///   - title: 房间标题。
    ///   - ownerUserID: 群主用户。
    ///   - capacityClass: 群容量等级。
    ///   - membershipRevision: 成员修订。
    ///   - createdAt: 房间创建时刻。
    init(
        sourceEventID: EventID, roomID: RoomID, title: String,
        ownerUserID: UserID, capacityClass: GroupCapacityClass,

        membershipRevision: UInt64, createdAt: Date
    ) {
        self.sourceEventID = sourceEventID
        self.roomID = roomID
        self.title = title
        self.ownerUserID = ownerUserID
        self.capacityClass = capacityClass
        self.membershipRevision = membershipRevision
        self.createdAt = createdAt
    }

    /// 从同步记录解码房间资料投影。
    ///
    /// 仅接受房间创建或成员变更事件，并要求标题非空、不含控制字符且不超过命令上限，
    /// 成员修订大于零、创建时刻不早于 Unix 纪元。
    ///
    /// - Parameter record: 房间或成员类同步记录。
    /// - Throws: 载荷无法解码、事件类型不符或字段越界时抛出
    ///   ``ClientProjectionError/invalidMessagePayload``。
    init(record: ClientSyncRecord, isRoomEvent: Bool) throws {
        let variant = try ClientWirePayloadDecoder.decodeGroupLifecycle(record.payload, isRoomEvent: isRoomEvent)
        let roomBytes: Data
        let rawTitle: String
        let ownerBytes: Data
        let capacityWire: IMGroupCapacityClass
        let revision: UInt64
        let createdAtMs: Int64
        switch variant {
        case .groupCreated(let wire):
            guard record.projectionKind == "room" else { throw ClientProjectionError.invalidMessagePayload }
            roomBytes = wire.roomID; rawTitle = wire.title; ownerBytes = wire.ownerUserID
            capacityWire = wire.capacityClass; revision = wire.membershipRevision; createdAtMs = wire.createdAtMs
        case .membershipChanged(let wire):
            guard record.projectionKind == "membership" else { throw ClientProjectionError.invalidMessagePayload }
            roomBytes = wire.roomID; rawTitle = wire.title; ownerBytes = wire.ownerUserID
            capacityWire = wire.capacityClass; revision = wire.membershipRevision; createdAtMs = wire.createdAtMs
        case .ownershipTransferred(let wire):
            guard record.projectionKind == "membership" else { throw ClientProjectionError.invalidMessagePayload }
            roomBytes = wire.roomID; rawTitle = wire.title; ownerBytes = wire.ownerUserID
            capacityWire = wire.capacityClass; revision = wire.membershipRevision; createdAtMs = wire.createdAtMs
        case .groupDissolved(let wire):
            guard record.projectionKind == "membership" else { throw ClientProjectionError.invalidMessagePayload }
            roomBytes = wire.roomID; rawTitle = wire.title; ownerBytes = wire.ownerUserID
            capacityWire = wire.capacityClass; revision = wire.membershipRevision; createdAtMs = wire.createdAtMs
        }
        let normalizedTitle = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedTitle.isEmpty,
              normalizedTitle.utf8.count <= GroupCreationIntent.maximumTitleUTF8Bytes,
              !normalizedTitle.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              revision > 0, revision <= UInt64(Int64.max),
              createdAtMs >= 0,
              let mode = RealtimeWirePrimitivesCodec.decode(capacityClass: capacityWire)
        else { throw ClientProjectionError.invalidMessagePayload }
        do {
            sourceEventID = record.sourceEventID
            roomID = try RoomID(wireBytes: roomBytes)
            title = normalizedTitle
            ownerUserID = try UserID(wireBytes: ownerBytes)
            capacityClass = mode
            membershipRevision = revision
            createdAt = Date(timeIntervalSince1970: TimeInterval(createdAtMs) / 1_000)
        } catch {
            throw ClientProjectionError.invalidMessagePayload
        }
    }
}
