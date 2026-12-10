import Foundation
import IMCore
import IMRealtimeProtocol
import SwiftProtobuf

/// 群公告的只读本地投影。
public struct ClientGroupAnnouncement: Equatable, Sendable {
    public let roomID: RoomID
    public let body: String
    public let revision: UInt64
    public let updatedAt: Date

    public init(roomID: RoomID, body: String, revision: UInt64, updatedAt: Date) {
        self.roomID = roomID
        self.body = body
        self.revision = revision
        self.updatedAt = updatedAt
    }
}

/// 群角色策略的只读本地投影。
public struct ClientGroupRolePolicy: Equatable, Sendable {
    public let roomID: RoomID
    public let role: RoomMembershipRole
    public let permissions: Set<GroupPermission>
    public let revision: UInt64

    public init(roomID: RoomID, role: RoomMembershipRole, permissions: Set<GroupPermission>, revision: UInt64) {
        self.roomID = roomID
        self.role = role
        self.permissions = permissions
        self.revision = revision
    }
}

/// 客户端房间事件流与个人同步流的确定性二进制 Protobuf 解码入口。
enum ClientWirePayloadDecoder {
    static func decodeRoomPayload(_ data: Data) throws -> IMRoomEventPayload {
        guard !data.isEmpty,
              let wire = try? IMRoomEventPayload(serializedBytes: data),
              wire.kind != nil,
              wire.unknownFields.data.isEmpty
        else {
            throw ClientProjectionError.invalidMessagePayload
        }
        return wire
    }

    static func decodePersonalPayload(_ data: Data) throws -> IMPersonalSyncPayload {
        guard !data.isEmpty,
              let wire = try? IMPersonalSyncPayload(serializedBytes: data),
              wire.kind != nil,
              !wire.isOutboxOnlyCandidate,
              wire.unknownFields.data.isEmpty
        else {
            throw ClientProjectionError.invalidMessagePayload
        }
        return wire
    }

    enum GroupLifecycleVariant {
        case groupCreated(IMGroupCreatedPayload)
        case membershipChanged(IMGroupMembershipChangedPayload)
        case ownershipTransferred(IMGroupOwnershipTransferredPayload)
        case groupDissolved(IMGroupDissolvedPayload)
    }

    static func decodeGroupLifecycle(_ data: Data, isRoomEvent: Bool) throws -> GroupLifecycleVariant {
        if isRoomEvent {
            let roomWire = try decodeRoomPayload(data)
            switch roomWire.kind {
            case .groupCreated(let v)?: return .groupCreated(v)
            case .membershipChanged(let v)?: return .membershipChanged(v)
            case .ownershipTransferred(let v)?: return .ownershipTransferred(v)
            case .groupDissolved(let v)?: return .groupDissolved(v)
            default: throw ClientProjectionError.invalidMessagePayload
            }
        } else {
            let personalWire = try decodePersonalPayload(data)
            switch personalWire.kind {
            case .groupCreated(let v)?: return .groupCreated(v)
            case .membershipChanged(let v)?: return .membershipChanged(v)
            case .ownershipTransferred(let v)?: return .ownershipTransferred(v)
            case .groupDissolved(let v)?: return .groupDissolved(v)
            default: throw ClientProjectionError.invalidMessagePayload
            }
        }
    }
}
