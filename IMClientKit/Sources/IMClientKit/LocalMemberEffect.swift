import Crypto
import Foundation
import IMCore
import IMRealtimeProtocol

/// A member's version belongs to its source event, independently of the viewer's membership.
struct LocalMemberEffect {
    let source: String
    let room: String
    let user: String
    let revision: Int64
    let action: String
    let role: String?
    let roomSequence: Int64?
    let projectionSequence: Int64
    let digest: Data

    enum OwnershipMember { case previousOwner, newOwner }

    init(
        record: ClientSyncRecord,
        ownershipMember: OwnershipMember? = nil,
        expectedRoomID: RoomID? = nil,
        expectedRoomSequence: UInt64? = nil,
        isRoomEvent: Bool
    ) throws {
        do {
            guard let projection = Int64(exactly: record.sequence), projection > 0 else {
                throw ClientProjectionError.invalidMessagePayload
            }
            let parsedRoom: RoomID
            let memberUser: UserID
            let parsedRevision: Int64
            let parsedAction: String
            let parsedRole: String?
            let wireRoomSequence: Int64?
            let actorUser: UserID?
            let serverCreatedAtMs: Int64?

            if let ownershipMember {
                guard record.projectionKind == "membership" else {
                    throw ClientProjectionError.invalidMessagePayload
                }
                let variant = try ClientWirePayloadDecoder.decodeGroupLifecycle(record.payload, isRoomEvent: isRoomEvent)
                guard case .ownershipTransferred(let wire) = variant,
                      let revSigned = Int64(exactly: wire.membershipRevision), revSigned > 0
                else { throw ClientProjectionError.invalidMessagePayload }
                let previousUser = try UserID(wireBytes: wire.previousOwnerUserID)
                let newOwnerUser = try UserID(wireBytes: wire.ownerUserID)
                let parsedActor = try UserID(wireBytes: wire.actorUserID)
                guard previousUser != newOwnerUser, parsedActor == previousUser else {
                    throw ClientProjectionError.invalidMessagePayload
                }
                parsedRoom = try RoomID(wireBytes: wire.roomID)
                memberUser = ownershipMember == .previousOwner ? previousUser : newOwnerUser
                parsedRevision = revSigned
                parsedAction = "role"
                parsedRole = ownershipMember == .previousOwner ? "member" : "owner"
                if wire.hasRoomSequence {
                    guard let seq = Int64(exactly: wire.roomSequence), seq > 0 else {
                        throw ClientProjectionError.invalidMessagePayload
                    }
                    wireRoomSequence = seq
                } else {
                    wireRoomSequence = nil
                }
                actorUser = parsedActor
                if wire.hasServerCreatedAtMs {
                    guard wire.serverCreatedAtMs >= 0 else { throw ClientProjectionError.invalidMessagePayload }
                    serverCreatedAtMs = wire.serverCreatedAtMs
                } else {
                    serverCreatedAtMs = nil
                }
            } else if record.projectionKind == "membership" {
                let variant = try ClientWirePayloadDecoder.decodeGroupLifecycle(record.payload, isRoomEvent: isRoomEvent)
                guard case .membershipChanged(let wire) = variant,
                      let change = RealtimeWirePrimitivesCodec.decode(membershipAction: wire.action),
                      let revSigned = Int64(exactly: wire.membershipRevision), revSigned > 0
                else { throw ClientProjectionError.invalidMessagePayload }
                parsedRoom = try RoomID(wireBytes: wire.roomID)
                memberUser = try UserID(wireBytes: wire.targetUserID)
                parsedRevision = revSigned
                parsedAction = change.rawValue
                parsedRole = nil
                if wire.hasRoomSequence {
                    guard let seq = Int64(exactly: wire.roomSequence), seq > 0 else {
                        throw ClientProjectionError.invalidMessagePayload
                    }
                    wireRoomSequence = seq
                } else {
                    wireRoomSequence = nil
                }
                actorUser = wire.hasActorUserID ? try UserID(wireBytes: wire.actorUserID) : nil
                if wire.hasServerCreatedAtMs {
                    guard wire.serverCreatedAtMs >= 0 else { throw ClientProjectionError.invalidMessagePayload }
                    serverCreatedAtMs = wire.serverCreatedAtMs
                } else {
                    serverCreatedAtMs = nil
                }
            } else if record.projectionKind == "group_capability", isRoomEvent {
                let roomWire = try ClientWirePayloadDecoder.decodeRoomPayload(record.payload)
                guard case .memberRoleChanged(let wire)? = roomWire.kind,
                      let decodedRole = RealtimeWirePrimitivesCodec.decode(role: wire.role),
                      (decodedRole == .admin || decodedRole == .member),
                      let revSigned = Int64(exactly: wire.membershipRevision), revSigned > 0
                else { throw ClientProjectionError.invalidMessagePayload }
                parsedRoom = try RoomID(wireBytes: wire.roomID)
                memberUser = try UserID(wireBytes: wire.targetUserID)
                parsedRevision = revSigned
                parsedAction = "role"
                parsedRole = decodedRole.rawValue
                if wire.hasRoomSequence {
                    guard let seq = Int64(exactly: wire.roomSequence), seq > 0 else {
                        throw ClientProjectionError.invalidMessagePayload
                    }
                    wireRoomSequence = seq
                } else {
                    wireRoomSequence = nil
                }
                actorUser = wire.hasActorUserID ? try UserID(wireBytes: wire.actorUserID) : nil
                if wire.hasServerCreatedAtMs {
                    guard wire.serverCreatedAtMs >= 0 else { throw ClientProjectionError.invalidMessagePayload }
                    serverCreatedAtMs = wire.serverCreatedAtMs
                } else {
                    serverCreatedAtMs = nil
                }
            } else {
                throw ClientProjectionError.invalidMessagePayload
            }

            guard expectedRoomID == nil || expectedRoomID == parsedRoom else {
                throw ClientProjectionError.invalidMessagePayload
            }
            if let expectedRoomSequence {
                guard let sequence = Int64(exactly: expectedRoomSequence), sequence > 0,
                      wireRoomSequence == nil || wireRoomSequence == sequence
                else { throw ClientProjectionError.invalidMessagePayload }
                roomSequence = sequence
            } else {
                roomSequence = wireRoomSequence
            }
            source = record.sourceEventID.rawValue
            room = parsedRoom.rawValue
            user = memberUser.rawValue
            revision = parsedRevision
            action = parsedAction
            role = parsedRole
            projectionSequence = projection
            struct Canonical: Encodable {
                let version = 1
                let room: String; let user: String; let revision: Int64
                let action: String; let role: String?; let actor: String?; let createdAt: Int64?
            }
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            digest = Data(SHA256.hash(data: try encoder.encode(Canonical(
                room: room,
                user: user,
                revision: revision,
                action: action,
                role: role,
                actor: actorUser?.rawValue,
                createdAt: serverCreatedAtMs
            ))))
        } catch {
            throw ClientProjectionError.invalidMessagePayload
        }
    }
}
