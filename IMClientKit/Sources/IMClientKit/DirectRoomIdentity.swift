import Foundation
import IMCore

/// 设备本地的私聊房间与公开身份关联，来自当前用户明确发起的身份解析。
///
/// 这是已授权查询的缓存，不是联系人关系或可靠同步投影；应与服务端资料分开管理。
public struct ClientDirectRoomIdentity: Equatable, Sendable {
    /// 本地关联的私聊房间。
    public let roomID: RoomID
    /// 用户明确解析过的目标公开身份。
    public let publicIdentity: PublicIdentity
    /// 该本地关联记录的更新时间。
    public let updatedAt: Date
    public let roomCreatedAt: Date

    /// 保存本地关联字段，不检查时间范围、房间权限或目标是否仍为当前公开身份。
    public init(roomID: RoomID, publicIdentity: PublicIdentity, updatedAt: Date, roomCreatedAt: Date) {
        self.roomID = roomID
        self.publicIdentity = publicIdentity
        self.updatedAt = updatedAt
        self.roomCreatedAt = roomCreatedAt
    }
}

/// 从增量同步或快照基线取得的权威私聊资料投影。
///
/// 与设备本地的显式查询缓存分离，使同步重置可以只替换服务端拥有的状态。
public struct ClientDirectRoomProfileProjection: Equatable, Sendable {
    /// 该投影对应的源事件身份。
    public let sourceEventID: EventID
    /// 资料所属私聊房间。
    public let roomID: RoomID
    /// 服务端投影中的目标公开身份。
    public let publicIdentity: PublicIdentity
    /// 服务端资料修订号，同步解码入口要求大于零。
    public let revision: UInt64
    /// 服务端资料更新时间。
    public let updatedAt: Date
    public let roomCreatedAt: Date

    /// 直接保存已准备的投影字段，不执行修订号或日期校验；来自传输的数据应走同步记录解码入口。
    public init(
        sourceEventID: EventID, roomID: RoomID,
        publicIdentity: PublicIdentity, revision: UInt64, updatedAt: Date, roomCreatedAt: Date
    ) {
        self.sourceEventID = sourceEventID
        self.roomID = roomID
        self.publicIdentity = publicIdentity
        self.revision = revision
        self.updatedAt = updatedAt
        self.roomCreatedAt = roomCreatedAt
    }

    /// 从 direct_room_profile 同步记录解码并校验资料投影。
    ///
    /// - Parameter record: 包含 JSON 资料负载的同步记录。
    /// - Throws: 投影类别、JSON、修订号或时间范围不符时抛出 invalidMessagePayload；标识及公开身份构造错误直接传播。
    ///
    /// 要求修订号大于零，Unix 毫秒时间非负；源事件身份来自记录，房间及目标身份来自负载。
    /// 不检查修订号是否连续、记录是否重复或时间是否晚于当前时钟，这些决策由应用投影层负责。
    public init(record: ClientSyncRecord) throws {
        guard record.projectionKind == "direct_room_profile" else {
            throw ClientProjectionError.invalidMessagePayload
        }
        let envelope = try ClientWirePayloadDecoder.decodePersonalPayload(record.payload)
        guard case .directRoomProfile(let wire)? = envelope.kind,
              wire.revision > 0, wire.revision <= UInt64(Int64.max),
              wire.updatedAtMs >= 0, wire.roomCreatedAtMs >= 0,
              let accountKind = RealtimeWirePrimitivesCodec.decode(accountKind: wire.accountKind)
        else { throw ClientProjectionError.invalidMessagePayload }
        sourceEventID = record.sourceEventID
        do {
            roomID = try RoomID(wireBytes: wire.roomID)
            let userID = try UserID(wireBytes: wire.targetUserID)
            publicIdentity = try .init(
                userID: userID,
                handle: .init(wire.publicHandle),
                displayName: wire.displayName,
                accountKind: accountKind
            )
        } catch is RealtimeWireCodecError {
            throw ClientProjectionError.invalidMessagePayload
        }
        roomCreatedAt = Date(timeIntervalSince1970: TimeInterval(wire.roomCreatedAtMs) / 1_000)
        revision = wire.revision
        updatedAt = Date(timeIntervalSince1970: TimeInterval(wire.updatedAtMs) / 1_000)
    }
}
