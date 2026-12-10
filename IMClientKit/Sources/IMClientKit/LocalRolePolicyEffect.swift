import Crypto
import Foundation
import IMCore

/// 本地角色策略变更效果。
///
/// 修订属于某个角色的来源事件，绝不能由房间级命令修订或接收者的个人游标推断得出。
struct LocalRolePolicyEffect {
    /// 来源事件标识。
    let sourceEventID: EventID
    /// 目标房间。
    let roomID: RoomID
    /// 目标角色。
    let role: RoomMembershipRole
    /// 策略修订。
    let revision: Int64
    /// 解析后的权限集合。
    let permissions: Set<GroupPermission>
    /// 权限集合的规范 JSON 编码。
    let encodedPermissions: Data
    /// 已验证的来源房间序号，正文省略时取房间日志外层。
    let roomSequence: Int64
    /// 由房间、角色、修订、权限、发起者与时间戳计算的规范摘要。
    let digest: Data

    /// 从同步记录解码角色策略效果。
    ///
    /// - Parameters:
    ///   - record: 角色权限变更类型的同步记录。
    ///   - expectedRoomSequence: 期望的房间序号；给出且载荷含序号时必须一致。
    ///   - expectedRoomID: 期望的房间；给出时必须与载荷一致。
    /// - Throws: 载荷无法解码、事件类型不符、角色为群主或未知、
    ///   权限存在重复或未知取值，或与期望值不一致时抛出
    ///   ``ClientProjectionError/invalidMessagePayload``。
    init(record: ClientSyncRecord, expectedRoomSequence: UInt64? = nil, expectedRoomID: RoomID? = nil) throws {
        do {
            guard record.projectionKind == "group_capability" else {
                throw ClientProjectionError.invalidMessagePayload
            }
            let envelope = try ClientWirePayloadDecoder.decodeRoomPayload(record.payload)
            guard case .rolePermissionsChanged(let wire)? = envelope.kind,
                  let revSigned = Int64(exactly: wire.revision), revSigned > 0,
                  let parsedRole = RealtimeWirePrimitivesCodec.decode(role: wire.role),
                  parsedRole != .owner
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
            let serverCreatedAtMs: Int64?
            if wire.hasServerCreatedAtMs {
                guard wire.serverCreatedAtMs >= 0 else { throw ClientProjectionError.invalidMessagePayload }
                serverCreatedAtMs = wire.serverCreatedAtMs
            } else {
                serverCreatedAtMs = nil
            }
            let actor = wire.hasActorUserID ? try UserID(wireBytes: wire.actorUserID) : nil
            let parsedPermissions = Set(wire.permissions.compactMap(RealtimeWirePrimitivesCodec.decode(permission:)))
            guard parsedPermissions.count == wire.permissions.count else {
                throw ClientProjectionError.invalidMessagePayload
            }
            roomID = try RoomID(wireBytes: wire.roomID)
            guard expectedRoomID == nil || expectedRoomID == roomID else {
                throw ClientProjectionError.invalidMessagePayload
            }
            if let expectedRoomSequence, let sequence = wireSeq {
                guard UInt64(sequence) == expectedRoomSequence else {
                    throw ClientProjectionError.invalidMessagePayload
                }
            }
            sourceEventID = record.sourceEventID
            role = parsedRole
            revision = revSigned
            permissions = parsedPermissions
            guard let sequence = wireSeq ?? expectedRoomSequence.flatMap(Int64.init(exactly:)), sequence > 0
            else { throw ClientProjectionError.invalidMessagePayload }
            roomSequence = sequence
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encodedPermissions = try encoder.encode(parsedPermissions.map(\.rawValue).sorted())
            struct Canonical: Encodable {
                let version = 1
                let room: String; let role: String; let revision: Int64; let permissions: [String]
                let actor: String?; let createdAt: Int64?
            }
            digest = Data(SHA256.hash(data: try encoder.encode(Canonical(
                room: roomID.rawValue, role: role.rawValue, revision: revision,
                permissions: parsedPermissions.map(\.rawValue).sorted(),
                actor: actor?.rawValue, createdAt: serverCreatedAtMs
            ))))
        } catch { throw ClientProjectionError.invalidMessagePayload }
    }
}
